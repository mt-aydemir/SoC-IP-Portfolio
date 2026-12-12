#!/usr/bin/env python3
"""Build the SoC IP Portfolio reference manual as one self-contained HTML page.

Everything on the page is read from the repository and from one regression's
reports, nothing is typed in by hand:

* the catalogue and its order from the category CMakeLists (add_ip_category)
* each IP's add_ip() call: top, sources, dependencies, parameters, stages
* the RTL module header: parameters, ports and the comments that group them,
  from which the block symbol is drawn
* the IP's README: summary, key facts, and every section as written
* build/reports: synthesis cells and area, STA slack, and per-stage results,
  read with scripts/build_site.py so the page and the published report agree

build_site.py writes it to manual/index.html of the GitHub Pages site, next to
the documentation and the reports it was read from. To build it on its own:

    python3 scripts/build_manual.py --root . --reports build/reports --out manual.html
"""
from __future__ import annotations

import argparse
import datetime
import html
import json
import os
import re
import subprocess
import sys
from pathlib import Path

esc = html.escape

# ---------------------------------------------------------------------------
# Catalogue
# ---------------------------------------------------------------------------
CAT_ORDER = ["arithmetic", "memory", "bus", "peripherals", "dsp", "ml",
             "crypto", "clocking", "cdc", "examples"]
CAT_TITLE = {
    "arithmetic": "Arithmetic", "memory": "Memory",
    "bus": "Bus interconnect", "peripherals": "Peripherals",
    "dsp": "Signal processing", "ml": "Machine learning",
    "crypto": "Cryptography", "clocking": "Clocking and reset",
    "cdc": "Clock domain crossing", "examples": "Integration examples",
}
STAGES = ["lint", "sim", "svtb", "formal", "equiv", "uvm", "synth", "sta"]
STAGE_TITLE = {"lint": "Lint", "sim": "cocotb", "svtb": "SV testbench",
               "formal": "Formal", "equiv": "Equivalence", "uvm": "UVM", "synth": "Synthesis",
               "sta": "Timing"}

ADD_IP_KEYS = {"NAME", "TOP", "CATEGORY", "CLOCK_PERIOD_NS", "CLOCK_PORT",
               "TIMESCALE", "SVTB", "SVTB_TOP", "STA_SDC", "SDC_INST_VAR",
               "FORMAL_TOP", "FORMAL_DEPTH", "EQUIV_TOP", "EQUIV_GOLD", "UVM_TOP", "SOURCES", "DEPENDS",
               "COCOTB_MODULES", "PARAMS", "LINT_ARGS", "SYNTH_ARGS",
               "SDC_VARS", "SDC_CLOCKS", "FORMAL_SOURCES", "FORMAL_PARAMS",
               "UVM_SOURCES", "UVM_TESTS", "UVM_CONFIGS", "NO_LINT", "NO_SIM",
               "NO_SYNTH", "NO_STA", "FORMAL_MULTICLOCK"}


def strip_cmake_comments(text: str) -> str:
    return "\n".join(line.split("#", 1)[0] for line in text.splitlines())


def cmake_header(text: str) -> str:
    """The comment block above the first command, without the rules."""
    out = []
    for line in text.splitlines():
        if not line.startswith("#"):
            break
        body = line[1:].strip()
        if set(body) <= {"=", "-"}:
            continue
        out.append(line[1:].rstrip()[1:] if line[1:2] == " " else line[1:].rstrip())
    return "\n".join(out).strip()


def parse_add_ip(text: str) -> dict:
    m = re.search(r"add_ip\s*\((.*?)\)\s*$", strip_cmake_comments(text), re.S | re.M)
    if not m:
        return {}
    cfg: dict = {}
    key = None
    for tok in m.group(1).split():
        if tok in ADD_IP_KEYS:
            key = tok
            cfg.setdefault(key, [])
        elif key:
            cfg[key].append(tok)
    return cfg


def category_order(root: Path, cat: str) -> list[str]:
    f = root / "ip" / cat / "CMakeLists.txt"
    m = re.search(r"add_ip_category\s*\(\s*\w+(.*?)\)", strip_cmake_comments(
        f.read_text(encoding="utf-8")), re.S)
    return m.group(1).split() if m else []


def category_blurb(root: Path, cat: str) -> str:
    f = root / ("examples" if cat == "examples" else f"ip/{cat}") / "CMakeLists.txt"
    head = cmake_header(f.read_text(encoding="utf-8"))
    first, _, rest = head.partition("\n")
    first = re.sub(r"^\S+\s*-\s*", "", first).strip()
    return first[:1].upper() + first[1:] if first else ""


# ---------------------------------------------------------------------------
# RTL header: parameters and ports
# ---------------------------------------------------------------------------
def matching(text: str, start: int) -> int:
    """Index just past the parenthesis that closes the one at text[start]."""
    depth = 0
    i = start
    while i < len(text):
        c = text[i]
        if text.startswith("//", i):
            i = text.find("\n", i)
            if i < 0:
                return len(text)
            continue
        if c == "(":
            depth += 1
        elif c == ")":
            depth -= 1
            if depth == 0:
                return i + 1
        i += 1
    return len(text)


def width_of(dims: str) -> str:
    """'[DATA_WIDTH-1:0]' -> 'DATA_WIDTH', '[7:0]' -> '8', '[7:0][31:0]' -> '8x32'."""
    parts = re.findall(r"\[([^\]]+)\]", dims)
    if not parts:
        return "1"
    out = []
    for p in parts:
        hi, _, lo = p.partition(":")
        hi, lo = hi.strip(), lo.strip()
        if lo == "0":
            if re.fullmatch(r"\d+", hi):
                out.append(str(int(hi) + 1))
                continue
            m = re.fullmatch(r"(.+?)\s*-\s*1", hi)
            if m:
                w = m.group(1).strip()
                if w.startswith("(") and w.endswith(")") and matching(w, 0) == len(w):
                    w = w[1:-1]
                out.append(w)
                continue
        out.append(p.replace(" ", ""))
    return "×".join(out)


def parse_rtl(root_ip: Path, sources: list[str], top: str) -> dict:
    text = ""
    for s in sources:
        t = (root_ip / s).read_text(encoding="utf-8", errors="replace")
        if re.search(rf"^\s*module\s+{re.escape(top)}\b", t, re.M):
            text = t
            break
    if not text:
        return {"params": [], "ports": []}
    m = re.search(rf"^\s*module\s+{re.escape(top)}\b", text, re.M)
    i = m.end()
    params: list[dict] = []
    j = text.find("#", i)
    k = text.find("(", i)
    if 0 <= j < k:
        p0 = text.find("(", j)
        p1 = matching(text, p0)
        body = text[p0 + 1:p1 - 1]
        for line in body.splitlines():
            code, _, note = line.partition("//")
            pm = re.search(r"(?:parameter|localparam)?\s*(?:type\s+)?(?:[\w\s]*?(?:\[[^\]]*\]\s*)*)\b(\w+)\s*=\s*(.+?)\s*,?\s*$", code)
            if pm and "parameter" in code:
                params.append({"name": pm.group(1), "default": pm.group(2).rstrip(","),
                               "note": note.strip()})
        k = text.find("(", p1)
    p1 = matching(text, k)
    body = text[k + 1:p1 - 1]
    ports: list[dict] = []
    group = ""
    last_dir, last_w = "in", "1"
    for line in body.splitlines():
        code, _, note = line.partition("//")
        code = code.strip()
        if not code:
            if note.strip() and not ports or note.strip() and not code:
                g = note.strip()
                if g and not g.startswith("-"):
                    group = g
            continue
        dm = re.match(r"(input|output|inout)\b\s*(.*)", code)
        if dm:
            last_dir = {"input": "in", "output": "out", "inout": "inout"}[dm.group(1)]
            rest = dm.group(2)
            rest = re.sub(r"^(?:wire|logic|reg|var|tri|signed|unsigned|\s)+", "", rest)
            tm = re.match(r"^((?:\[[^\]]*\]\s*)*)(.*)$", rest)
            last_w = width_of(tm.group(1))
            names = tm.group(2)
        elif re.match(r"[A-Za-z_]\w*\s*(,|$|\[)", code):
            names = code
        else:
            continue
        for nm in names.split(","):
            nm = nm.strip()
            if not nm:
                continue
            um = re.match(r"([A-Za-z_]\w*)\s*((?:\[[^\]]*\])*)", nm)
            if not um:
                continue
            w = last_w
            if um.group(2):
                w = f"{w} [{width_of(um.group(2))}]"
            ports.append({"name": um.group(1), "dir": last_dir, "width": w,
                          "group": group, "note": note.strip()})
    return {"params": params, "ports": ports}


# ---------------------------------------------------------------------------
# Markdown (the subset the READMEs use)
# ---------------------------------------------------------------------------
def inline(md: str, ip_names: set[str], in_link: bool = False) -> str:
    """Links first (their label may hold code), then code spans, then text.

    Bold may wrap a code span, so it is marked before the split and turned
    into <strong> after it."""
    if in_link:
        return _inline(md, ip_names, True)
    parts = re.split(r"(``.+?``|`[^`]+`)", md)
    md = "".join(p if k % 2 else re.sub(r"\*\*(.+?)\*\*", "\x01\\1\x02", p)
                 for k, p in enumerate(parts))
    return _inline(md, ip_names, False).replace("\x01", "<strong>").replace("\x02", "</strong>")


def _inline(md: str, ip_names: set[str], in_link: bool) -> str:
    out = []
    pos = 0
    for m in re.finditer(r"\[((?:[^\]`]|`[^`]*`)+)\]\(([^)\s]+)\)|``\s?(.+?)\s?``|`([^`]+)`", md):
        out.append(inline_text(md[pos:m.start()], ip_names))
        if m.group(3) is not None or m.group(4) is not None:
            code = m.group(3) if m.group(3) is not None else m.group(4)
            if code in ip_names and not in_link:
                out.append(f'<a href="#ip-{esc(code)}"><code>{esc(code)}</code></a>')
            else:
                out.append(f"<code>{esc(code)}</code>")
        else:
            label = inline(m.group(1), ip_names, in_link=True)
            href = m.group(2)
            name = href.rstrip("/").split("/")[-1].replace(".md", "")
            if href.startswith("http"):
                out.append(f'<a href="{esc(href)}">{label}</a>')
            elif name in ip_names and not in_link:
                out.append(f'<a href="#ip-{esc(name)}">{label}</a>')
            else:
                out.append(label)  # a file of the repository: shown, not linked
        pos = m.end()
    out.append(inline_text(md[pos:], ip_names))
    return "".join(out)


def inline_text(t: str, ip_names: set[str]) -> str:
    t = esc(t, quote=False)

    def link(m):
        label, href = m.group(1), m.group(2)
        if href.startswith("http"):
            return f'<a href="{esc(href)}">{label}</a>'
        name = href.rstrip("/").split("/")[-1].replace(".md", "")
        if name in ip_names:
            return f'<a href="#ip-{name}">{label}</a>'
        return label
    t = re.sub(r"\[([^\]]+)\]\(([^)]+)\)", link, t)
    t = re.sub(r"(?<![\w*])\*(?!\s)(.+?)(?<!\s)\*(?![\w*])", r"<em>\1</em>", t)
    t = t.replace(" -- ", " – ")
    return t


def md_table(rows: list[str], ip_names: set[str]) -> str:
    cells = [[c.strip() for c in r.strip().strip("|").split("|")] for r in rows]
    if len(cells) < 2:
        return ""
    head, body = cells[0], cells[2:]
    blank_head = all(not h for h in head)
    numeric = [all(re.fullmatch(r"[-+~≈\d.,%x ]+", r[i] or "0") for r in body if i < len(r))
               for i in range(len(head))]
    wordy = len(head) > 3 or any(len(" ".join(r)) > 90 for r in body)
    cls = ' class="stack"' if wordy and not blank_head else ""
    out = [f"<div class=\"scroll\"><table{cls}>"]
    if not blank_head:
        out.append("<thead><tr>" + "".join(f"<th>{inline(h, ip_names)}</th>" for h in head) + "</tr></thead>")
    out.append("<tbody>")
    for r in body:
        tds = []
        for i, c in enumerate(r):
            num = ' class="num"' if i < len(numeric) and numeric[i] and i > 0 else ""
            tds.append(f"<td{num}>{inline(c, ip_names)}</td>")
        out.append("<tr>" + "".join(tds) + "</tr>")
    out.append("</tbody></table></div>")
    return "".join(out)


def markdown(md: str, ip_names: set[str], hlevel: int = 4) -> str:
    lines = md.splitlines()
    out: list[str] = []
    i = 0
    while i < len(lines):
        ln = lines[i]
        if ln.startswith("```"):
            lang = ln[3:].strip()
            j = i + 1
            block = []
            while j < len(lines) and not lines[j].startswith("```"):
                block.append(lines[j])
                j += 1
            out.append(code_block("\n".join(block), lang))
            i = j + 1
            continue
        hm = re.match(r"(#{2,4})\s+(.*)", ln)
        if hm:
            lvl = min(6, hlevel + len(hm.group(1)) - 2)
            out.append(f"<h{lvl}>{inline(hm.group(2), ip_names)}</h{lvl}>")
            i += 1
            continue
        if ln.lstrip().startswith("|"):
            rows = []
            while i < len(lines) and lines[i].lstrip().startswith("|"):
                rows.append(lines[i])
                i += 1
            out.append(md_table(rows, ip_names))
            continue
        lm = re.match(r"(\s*)([-*]|\d+\.)\s+(.*)", ln)
        if lm:
            tag = "ol" if lm.group(2)[0].isdigit() else "ul"
            items = []
            while i < len(lines):
                lm = re.match(r"(\s*)([-*]|\d+\.)\s+(.*)", lines[i])
                if lm:
                    items.append(lm.group(3))
                elif lines[i].startswith("  ") and lines[i].strip() and items:
                    items[-1] += " " + lines[i].strip()
                else:
                    break
                i += 1
            out.append(f"<{tag}>" + "".join(f"<li>{inline(t, ip_names)}</li>" for t in items) + f"</{tag}>")
            continue
        if ln.startswith(">"):
            q = []
            while i < len(lines) and lines[i].startswith(">"):
                q.append(lines[i][1:].strip())
                i += 1
            out.append(f"<blockquote>{inline(' '.join(q), ip_names)}</blockquote>")
            continue
        if not ln.strip():
            i += 1
            continue
        para = []
        while i < len(lines) and lines[i].strip() and not re.match(r"(```|#{2,4}\s|\s*\||\s*([-*]|\d+\.)\s|>)", lines[i]):
            para.append(lines[i].strip())
            i += 1
        out.append(f"<p>{inline(' '.join(para), ip_names)}</p>")
    return "\n".join(out)


SV_KW = r"\b(module|endmodule|input|output|inout|wire|logic|reg|parameter|localparam|always_ff|always_comb|always|assign|begin|end|if|else|posedge|negedge|int|unsigned|signed|for|generate|endgenerate|case|endcase|typedef|struct|packed|enum|function|endfunction)\b"


def code_block(code: str, lang: str = "") -> str:
    body = esc(code, quote=False)
    if lang in ("systemverilog", "verilog", "sv"):
        parts = re.split(r"(//[^\n]*)", body)
        body = "".join(f'<span class="c">{p}</span>' if p.startswith("//")
                       else re.sub(SV_KW, r'<span class="k">\1</span>', p) for p in parts)
    elif lang in ("bash", "sh", "console", ""):
        body = re.sub(r"(#[^\n]*)", r'<span class="c">\1</span>', body)
    label = {"systemverilog": "SystemVerilog", "bash": "Shell", "tcl": "Tcl",
             "c": "C", "python": "Python"}.get(lang, lang or "Text")
    return (f'<div class="code"><div class="code-bar"><span>{esc(label)}</span>'
            f'<button type="button" class="copy">Copy</button></div><pre><code>{body}</code></pre></div>')


def split_readme(md: str) -> dict:
    """Title, summary, key facts and the remaining ## sections, in order."""
    lines = md.splitlines()
    i = 0
    while i < len(lines) and not lines[i].startswith("# "):
        i += 1
    i += 1
    summary = []
    while i < len(lines) and not lines[i].strip():
        i += 1
    while i < len(lines) and lines[i].strip() and not lines[i].lstrip().startswith("|"):
        summary.append(lines[i].strip())
        i += 1
    facts = []
    while i < len(lines) and not lines[i].startswith("## "):
        fm = re.match(r"\|\s*\*\*(.+?)\*\*\s*\|\s*(.*?)\s*\|\s*$", lines[i])
        if fm:
            facts.append((fm.group(1), fm.group(2)))
        elif lines[i].strip() and not lines[i].lstrip().startswith("|"):
            summary.append(lines[i].strip())
        i += 1
    sections = []
    cur = None
    for ln in lines[i:]:
        if ln.startswith("## "):
            cur = [ln[3:].strip(), []]
            sections.append(cur)
        elif cur:
            cur[1].append(ln)
    return {"summary": " ".join(summary), "facts": facts,
            "sections": [(t, "\n".join(b).strip()) for t, b in sections]}


# ---------------------------------------------------------------------------
# Block symbol
# ---------------------------------------------------------------------------
CH = 7.3  # px per character at 12px monospace


def symbol_svg(top: str, ports: list[dict]) -> str:
    left = [p for p in ports if p["dir"] == "in"]
    right = [p for p in ports if p["dir"] != "in"]

    def rows(side):
        out, g = [], None
        for p in side:
            if out and p["group"] != g:
                out.append(None)
            g = p["group"]
            out.append(p)
        return out
    L, R = rows(left), rows(right)
    row = 20
    n = max(len(L), len(R), 1)
    lname = max([len(p["name"]) for p in left] or [0])
    rname = max([len(p["name"]) for p in right] or [0])
    lw = max([len(p["width"]) for p in left if p["width"] != "1"] or [0])
    rw = max([len(p["width"]) for p in right if p["width"] != "1"] or [0])
    stubL = max(34, lw * 6.4 + 22)
    stubR = max(34, rw * 6.4 + 22)
    boxW = max(lname * CH + rname * CH + 56, len(top) * 8.6 + 40, 170)
    head = 34
    boxH = head + n * row + 12
    W = stubL + boxW + stubR + 4
    H = boxH + 8
    x0 = stubL + 2
    s = [f'<svg viewBox="0 0 {W:.0f} {H:.0f}" width="{W:.0f}" role="img" '
         f'aria-label="Block symbol of {esc(top)}: {len(left)} inputs on the left, '
         f'{len(right)} outputs on the right" class="sym">',
         f'<rect x="{x0}" y="2" width="{boxW:.0f}" height="{boxH}" class="sym-box"/>',
         f'<rect x="{x0}" y="2" width="{boxW:.0f}" height="{head - 6}" class="sym-head"/>',
         f'<text x="{x0 + boxW / 2:.0f}" y="{2 + head / 2 + 1:.0f}" class="sym-title">{esc(top)}</text>']

    def pin(p, y, side):
        bus = p["width"] != "1"
        if side == "L":
            xa, xb, tx, anchor = 2, x0, x0 + 8, "start"
        else:
            xa, xb, tx, anchor = x0 + boxW, x0 + boxW + stubR, x0 + boxW - 8, "end"
        cls = "pin bus" if bus else "pin"
        s.append(f'<line x1="{xa:.0f}" y1="{y}" x2="{xb:.0f}" y2="{y}" class="{cls}"/>')
        if side == "L":
            s.append(f'<path d="M{xb - 7:.0f} {y - 4}L{xb - 1:.0f} {y}L{xb - 7:.0f} {y + 4}" class="arrow"/>')
        elif p["dir"] == "out":
            s.append(f'<path d="M{xb - 7:.0f} {y - 4}L{xb - 1:.0f} {y}L{xb - 7:.0f} {y + 4}" class="arrow"/>')
        else:
            s.append(f'<path d="M{xb - 8:.0f} {y}L{xb - 4:.0f} {y - 4}L{xb:.0f} {y}L{xb - 4:.0f} {y + 4}Z" class="arrow"/>')
        if bus:
            mx = (xa + xb) / 2
            s.append(f'<line x1="{mx - 4:.0f}" y1="{y + 5}" x2="{mx + 4:.0f}" y2="{y - 5}" class="slash"/>')
            s.append(f'<text x="{mx:.0f}" y="{y - 6}" class="sym-w">{esc(p["width"])}</text>')
        s.append(f'<text x="{tx:.0f}" y="{y + 4}" text-anchor="{anchor}" class="sym-pin">{esc(p["name"])}</text>')

    for side, lst in (("L", L), ("R", R)):
        for k, p in enumerate(lst):
            if p:
                pin(p, 2 + head + 6 + k * row, side)
    s.append("</svg>")
    return "".join(s)


# ---------------------------------------------------------------------------
# Reports
# ---------------------------------------------------------------------------
def sta_figures(reports: Path, name: str) -> dict:
    f = reports / "sta" / f"{name}.rpt"
    if not f.is_file():
        return {}
    t = f.read_text(encoding="utf-8", errors="replace")
    out = {}
    m = re.search(r"period=([\d.]+)\s*ns", t)
    if m:
        out["period"] = float(m.group(1))
    m = re.search(r"worst slack max\s+(-?[\d.]+)", t)
    if m:
        out["setup"] = float(m.group(1))
    m = re.search(r"worst slack min\s+(-?[\d.]+)", t)
    if m:
        out["hold"] = float(m.group(1))
    return out


def synth_figures(reports: Path, name: str) -> dict:
    f = reports / "synth" / f"{name}.json"
    if not f.is_file():
        return {}
    try:
        return json.loads(f.read_text(encoding="utf-8"))
    except ValueError:
        return {}


# ---------------------------------------------------------------------------
# Page
# ---------------------------------------------------------------------------
def git(root: Path, *args: str) -> str:
    try:
        return subprocess.run(["git", "-C", str(root), *args], capture_output=True,
                              text=True, check=True).stdout.strip()
    except (OSError, subprocess.CalledProcessError):
        return ""


def collect(root: Path, reports: Path) -> list[dict]:
    sys.path.insert(0, str(root / "scripts"))
    import build_site  # noqa: E402  (the report readers the published site uses)
    table = build_site.summarise(reports) if reports.is_dir() else {}
    ips = []
    for cat in CAT_ORDER:
        if cat == "examples":
            base = root / "examples"
            names = sorted(d.name for d in base.iterdir()
                           if (d / "CMakeLists.txt").is_file())
        else:
            base = root / "ip" / cat
            names = category_order(root, cat)
        for name in names:
            d = base / name
            cfg = parse_add_ip((d / "CMakeLists.txt").read_text(encoding="utf-8"))
            if not cfg:
                continue
            # The IP's name is add_ip's NAME (cdc/sync_2ff is cdc_sync_2ff):
            # reports, DEPENDS and the anchors all use it.
            name = (cfg.get("NAME") or [name])[0]
            top = (cfg.get("TOP") or [name])[0]
            rtl = parse_rtl(d, cfg.get("SOURCES", []), top)
            readme = d / "README.md"
            rd = split_readme(readme.read_text(encoding="utf-8")) if readme.is_file() else \
                {"summary": "", "facts": [], "sections": []}
            version = ""
            ch = d / "CHANGELOG.md"
            if ch.is_file():
                vm = re.search(r"^## \[(\d+\.\d+\.\d+)\]", ch.read_text(encoding="utf-8"), re.M)
                version = vm.group(1) if vm else ""
            stages = {}
            for st in STAGES:
                runs = table.get(name, {}).get(st, [])
                if runs:
                    stages[st] = all(r[1] for r in runs)
            ips.append({
                "name": name, "cat": cat, "top": top, "cfg": cfg, "rtl": rtl,
                "readme": rd, "version": version, "stages": stages,
                "runs": table.get(name, {}),
                "synth": synth_figures(reports, name),
                "sta": sta_figures(reports, name),
                "cmake_note": cmake_header((d / "CMakeLists.txt").read_text(encoding="utf-8")),
            })
    return ips


def fmt_num(v) -> str:
    if isinstance(v, (int, float)):
        return f"{v:,.0f}".replace(",", " ")
    return "–"


def stage_strip(ip: dict) -> str:
    cells = []
    for st in STAGES:
        state = ip["stages"].get(st)
        cls = "none" if state is None else ("ok" if state else "bad")
        word = {"none": "not run", "ok": "passed", "bad": "failed"}[cls]
        cells.append(f'<i class="{cls}" title="{STAGE_TITLE[st]}: {word}"></i>')
    return f'<span class="strip" aria-label="flow stages">{"".join(cells)}</span>'


def datasheet(ip: dict, ip_names: set[str], used_by: dict) -> str:
    rd, cfg, rtl = ip["readme"], ip["cfg"], ip["rtl"]
    name = ip["name"]
    out = [f'<section class="ds" id="ip-{esc(name)}">',
           f'<header class="ds-head"><h3><code>{esc(name)}</code></h3>',
           f'<p class="ds-sum">{inline(rd["summary"], ip_names) or "&nbsp;"}</p>',
           '<div class="ds-meta">']
    out.append(f'<span>{esc(CAT_TITLE[ip["cat"]])}</span>')
    if ip["version"]:
        out.append(f'<span>Version {esc(ip["version"])}</span>')
    out.append(f'<span>Top <code>{esc(ip["top"])}</code></span>')
    out.append(stage_strip(ip))
    out.append("</div></header>")

    # Symbol + facts
    sym = symbol_svg(ip["top"], rtl["ports"]) if rtl["ports"] else ""
    wide = sym and float(re.search(r'viewBox="0 0 (\d+)', sym).group(1)) > 440
    out.append(f'<div class="ds-top{" wide" if wide else ""}">')
    if rtl["ports"]:
        out.append(f'<figure class="sym-fig"><div class="scroll">{sym}</div>'
                   f'<figcaption>Block symbol, drawn from the RTL header: inputs left, '
                   f'outputs right, buses with their width.</figcaption></figure>')
    facts = [(k, v) for k, v in rd["facts"] if k.lower() not in ("licence", "license", "category", "top module", "depends on")]
    side = ['<div class="ds-side">']
    if facts:
        side.append('<table class="facts"><tbody>' + "".join(
            f"<tr><th>{esc(k)}</th><td>{inline(v, ip_names)}</td></tr>" for k, v in facts)
            + "</tbody></table>")
    impl = []
    sy, sta = ip["synth"], ip["sta"]
    if sy.get("status") == "pass":
        cells = fmt_num(sy.get("total_cells"))
        note = ""
        if sy.get("blackboxes"):
            note = f' <span class="muted">without {", ".join(esc(b) for b in sy["blackboxes"])}</span>'
        impl.append(f"<tr><th>Cells</th><td class=\"num\">{cells}{note}</td></tr>")
        impl.append(f"<tr><th>Area</th><td class=\"num\">{fmt_num(sy.get('area'))} <span class=\"muted\">generic library units</span></td></tr>")
    if sta.get("period") is not None and "setup" in sta:
        mhz = 1000 / sta["period"]
        impl.append(f"<tr><th>Clock</th><td class=\"num\">{sta['period']:g} ns <span class=\"muted\">{mhz:.0f} MHz</span></td></tr>")
        impl.append(f"<tr><th>Setup slack</th><td class=\"num\">{sta['setup']:+.2f} ns</td></tr>")
        if "hold" in sta:
            impl.append(f"<tr><th>Hold slack</th><td class=\"num\">{sta['hold']:+.2f} ns</td></tr>")
    params = cfg.get("PARAMS", [])
    if impl:
        cap = "Implementation, generic cell library"
        if params:
            cap += f" at {', '.join(params)}"
        side.append(f'<table class="facts impl"><caption>{esc(cap)}</caption><tbody>{"".join(impl)}</tbody></table>')
    deps = cfg.get("DEPENDS", [])
    if deps:
        side.append('<p class="rel"><span>Depends on</span> ' + ", ".join(
            f'<a href="#ip-{esc(d)}"><code>{esc(d)}</code></a>' for d in deps) + "</p>")
    if used_by.get(name):
        side.append('<p class="rel"><span>Used by</span> ' + ", ".join(
            f'<a href="#ip-{esc(d)}"><code>{esc(d)}</code></a>' for d in used_by[name]) + "</p>")
    side.append("</div>")
    out.extend(side)
    out.append("</div>")

    titles = [t.lower() for t, _ in rd["sections"]]
    body = []
    for title, text in rd["sections"]:
        body.append(f"<h4>{inline(title, ip_names)}</h4>")
        body.append(markdown(text, ip_names, hlevel=5))
    if rtl["ports"] and not any(t.startswith("interface") or "port" in t for t in titles):
        body.append("<h4>Interface</h4><p class=\"muted\">Read from the RTL header.</p>")
        rows = "".join(
            f"<tr><td><code>{esc(p['name'])}</code></td><td>{p['dir']}</td>"
            f"<td><code>{esc(p['width'])}</code></td><td>{esc(p['group'] if not p['note'] else p['note'])}</td></tr>"
            for p in rtl["ports"])
        body.append('<div class="scroll"><table class="stack"><thead><tr><th>Signal</th><th>Dir</th>'
                    f'<th>Width</th><th>Note</th></tr></thead><tbody>{rows}</tbody></table></div>')
    if rtl["params"] and not any(t.startswith("parameter") for t in titles):
        body.append("<h4>Parameters</h4><p class=\"muted\">Read from the RTL header.</p>")
        rows = "".join(f"<tr><td><code>{esc(p['name'])}</code></td><td><code>{esc(p['default'])}</code></td>"
                       f"<td>{esc(p['note'])}</td></tr>" for p in rtl["params"])
        body.append('<div class="scroll"><table class="stack"><thead><tr><th>Parameter</th><th>Default</th>'
                    f'<th>Note</th></tr></thead><tbody>{rows}</tbody></table></div>')
    if not rd["sections"] and ip["cmake_note"]:
        body.append(f"<p>{inline(' '.join(ip['cmake_note'].split()), ip_names)}</p>")
    out.append(f'<div class="ds-body">{"".join(body)}</div>')
    out.append("</section>")
    return "\n".join(out)


def build(root: Path, reports: Path) -> str:
    ips = collect(root, reports)
    ip_names = {ip["name"] for ip in ips}
    used_by: dict[str, list[str]] = {}
    for ip in ips:
        for d in ip["cfg"].get("DEPENDS", []):
            used_by.setdefault(d, []).append(ip["name"])
    commit = git(root, "rev-parse", "--short=10", "HEAD")
    branch = git(root, "branch", "--show-current") or os.environ.get("GITHUB_REF_NAME", "detached")
    when = git(root, "log", "-1", "--format=%cs") or datetime.date.today().isoformat()

    n_ip = sum(1 for ip in ips if ip["cat"] != "examples")
    n_ex = sum(1 for ip in ips if ip["cat"] == "examples")
    runs = [(ok) for ip in ips for st in ip["runs"].values() for _, ok, _ in st]
    n_runs, n_ok = len(runs), sum(runs)
    n_formal = sum(1 for ip in ips if "formal" in ip["stages"])
    n_uvm = sum(1 for ip in ips if "uvm" in ip["stages"])
    n_timed = sum(1 for ip in ips if ip["sta"].get("setup") is not None)
    cats = [c for c in CAT_ORDER if any(ip["cat"] == c for ip in ips)]

    # Map of the catalogue
    mapcols = []
    for c in cats:
        chips = "".join(
            f'<a class="chip" href="#ip-{esc(ip["name"])}"><span>{esc(ip["name"])}</span>{stage_strip(ip)}</a>'
            for ip in ips if ip["cat"] == c)
        mapcols.append(f'<div class="mapcol"><h3><a href="#cat-{c}">{esc(CAT_TITLE[c])}</a></h3>{chips}</div>')

    # Navigation
    nav = []
    for c in cats:
        items = "".join(f'<li><a href="#ip-{esc(ip["name"])}" data-n="{esc(ip["name"])}">{esc(ip["name"])}</a></li>'
                        for ip in ips if ip["cat"] == c)
        nav.append(f'<li class="navcat"><a href="#cat-{c}">{esc(CAT_TITLE[c])}</a><ul>{items}</ul></li>')

    chapters = []
    for idx, c in enumerate(cats, start=4):
        members = [ip for ip in ips if ip["cat"] == c]
        blurb = category_blurb(root, c)
        rows = "".join(
            f'<tr><td><a href="#ip-{esc(ip["name"])}"><code>{esc(ip["name"])}</code></a></td>'
            f'<td>{inline(ip["readme"]["summary"].split(". ")[0].rstrip("."), ip_names)}</td>'
            f'<td>{stage_strip(ip)}</td></tr>' for ip in members)
        chapters.append(
            f'<section class="chapter" id="cat-{c}"><div class="ch-head">'
            f'<h2><span class="no">{idx}</span>{esc(CAT_TITLE[c])}</h2>'
            + (f'<p class="lede">{esc(blurb.rstrip("."))}.</p>' if blurb else "") + '</div>'
            f'<div class="scroll"><table class="stack catalog"><thead><tr><th>Block</th><th>What it is</th><th>Flow</th></tr></thead>'
            f'<tbody>{rows}</tbody></table></div>'
            + "".join(datasheet(ip, ip_names, used_by) for ip in members) + "</section>")

    # Results matrix
    mrows = []
    for ip in ips:
        tds = []
        for st in STAGES:
            state = ip["stages"].get(st)
            tds.append('<td class="m-none">·</td>' if state is None else
                       ('<td class="m-ok">✓</td>' if state else '<td class="m-bad">✗</td>'))
        mrows.append(f'<tr><th><a href="#ip-{esc(ip["name"])}">{esc(ip["name"])}</a></th>{"".join(tds)}</tr>')
    matrix = ('<div class="scroll"><table class="matrix"><thead><tr><th>Block</th>'
              + "".join(f"<th>{STAGE_TITLE[s]}</th>" for s in STAGES)
              + f'</tr></thead><tbody>{"".join(mrows)}</tbody></table></div>')

    tpl = (Path(__file__).with_name("manual_template.html")).read_text(encoding="utf-8")
    fills = {
        "COMMIT": esc(commit), "BRANCH": esc(branch), "DATE": esc(when),
        "N_IP": str(n_ip), "N_EX": str(n_ex), "N_CAT": str(len([c for c in cats if c != "examples"])),
        "N_RUNS": str(n_runs), "N_OK": str(n_ok), "N_FORMAL": str(n_formal),
        "N_UVM": str(n_uvm), "N_TIMED": str(n_timed),
        "MAP": "".join(mapcols), "NAV": "".join(nav),
        "CHAPTERS": "\n".join(chapters), "MATRIX": matrix,
        "LAST_CH": str(4 + len(cats)),
    }
    for k, v in fills.items():
        tpl = tpl.replace("{{" + k + "}}", v)
    # Code blocks of the hand-written chapters are written as <pre data-lang>
    tpl = re.sub(r'<pre data-lang="(\w+)">(.*?)</pre>',
                 lambda m: code_block(html.unescape(m.group(2)).strip("\n"), m.group(1)), tpl, flags=re.S)
    return tpl


def main() -> int:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--root", required=True)
    p.add_argument("--reports", required=True)
    p.add_argument("--out", required=True)
    a = p.parse_args()
    page = build(Path(a.root), Path(a.reports))
    Path(a.out).write_text(page, encoding="utf-8")
    print(f"{a.out}: {len(page) / 1024:.0f} KiB")
    return 0


if __name__ == "__main__":
    sys.exit(main())
