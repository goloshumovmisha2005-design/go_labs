#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Генератор отчётов СЯТП. Титул и стили — из эталона, содержание автособираемое."""
import argparse
import copy
import importlib
import json
import re
import sys
import time
from pathlib import Path

from docx import Document
from docx.enum.section import WD_SECTION
from docx.enum.style import WD_STYLE_TYPE
from docx.enum.text import WD_ALIGN_PARAGRAPH, WD_TAB_ALIGNMENT, WD_TAB_LEADER
from docx.oxml import OxmlElement
from docx.oxml.ns import qn
from docx.shared import Cm, Pt, RGBColor

W = 16.5
TOC_ITEMS = ["Цель работы", "Задачи работы", "ХОД РАБОТЫ", "ВЫВОД"]
MARK = re.compile(r"\[ИЗМЕРИТЬ:\s*([^\]]+)\]")
TABLE_PT = 12


# ---------------- факты ----------------
def substitute(text, facts):
    if not facts:
        return text
    store = facts.get("facts", {})

    def repl(m):
        key = m.group(1).strip()
        f = store.get(key)
        if f and f.get("status") in ("measured", "derived") and f.get("value") is not None:
            return str(f["value"])
        return f"[ИЗМЕРИТЬ: {key}]"

    return MARK.sub(repl, text)


def walk_spec(node, facts):
    if isinstance(node, str):
        return substitute(node, facts)
    if isinstance(node, list):
        return [walk_spec(x, facts) for x in node]
    if isinstance(node, dict):
        return {k: walk_spec(v, facts) for k, v in node.items()}
    return node


# ---------------- шрифты ----------------
def force_font(rPr, name, half_pt):
    rf = rPr.get_or_add_rFonts()
    for a in ("asciiTheme", "hAnsiTheme", "eastAsiaTheme", "cstheme"):
        rf.attrib.pop(qn("w:" + a), None)
    for a in ("ascii", "hAnsi", "eastAsia", "cs"):
        rf.set(qn("w:" + a), name)
    for tag in ("w:sz", "w:szCs"):
        el = rPr.find(qn(tag))
        if el is None:
            el = OxmlElement(tag)
            rPr.append(el)
        el.set(qn("w:val"), str(half_pt))


def force_black(rPr):
    c = rPr.get_or_add_color()
    for a in ("themeColor", "themeShade", "themeTint"):
        c.attrib.pop(qn("w:" + a), None)
    c.set(qn("w:val"), "000000")


def harden(doc):
    dd = doc.styles.element.find(qn("w:docDefaults"))
    if dd is not None:
        rpd = dd.find(qn("w:rPrDefault"))
        if rpd is not None:
            rPr = rpd.find(qn("w:rPr"))
            if rPr is not None:
                force_font(rPr, "Times New Roman", 28)
                force_black(rPr)
                lg = rPr.find(qn("w:lang"))
                if lg is None:
                    lg = OxmlElement("w:lang")
                    rPr.append(lg)
                lg.set(qn("w:val"), "ru-RU")

    for s in doc.styles:
        try:
            rPr = s.element.get_or_add_rPr()
        except Exception:
            continue
        mono = s.name in ("Code", "Listing")
        force_font(rPr, "Courier New" if mono else "Times New Roman", 24 if mono else 28)
        force_black(rPr)

    n = doc.styles["Normal"]
    n.font.name = "Times New Roman"
    n.font.size = Pt(14)
    pf = n.paragraph_format
    pf.line_spacing = 1.5
    pf.first_line_indent = Cm(1.25)
    pf.alignment = WD_ALIGN_PARAGRAPH.JUSTIFY
    pf.space_before = Pt(0)
    pf.space_after = Pt(0)

    for name, center in (("Heading 1", True), ("Heading 2", False)):
        s = doc.styles[name]
        s.font.name = "Times New Roman"
        s.font.size = Pt(14)
        s.font.bold = True
        s.font.italic = False
        s.font.color.rgb = RGBColor(0, 0, 0)
        p = s.paragraph_format
        p.line_spacing = 1.5
        p.space_before = Pt(0)
        p.space_after = Pt(12)
        p.alignment = WD_ALIGN_PARAGRAPH.CENTER if center else WD_ALIGN_PARAGRAPH.LEFT
        p.first_line_indent = Cm(0 if center else 1.25)
        p.page_break_before = center
        p.keep_with_next = True

    if "Listing" not in [s.name for s in doc.styles]:
        doc.styles.add_style("Listing", WD_STYLE_TYPE.PARAGRAPH)
    ls = doc.styles["Listing"]
    ls.font.name = "Courier New"
    ls.font.size = Pt(12)
    lp = ls.paragraph_format
    lp.line_spacing = 1.0
    lp.first_line_indent = Cm(0)
    lp.left_indent = Cm(1.25)
    lp.space_before = Pt(0)
    lp.space_after = Pt(0)
    lp.alignment = WD_ALIGN_PARAGRAPH.LEFT

    for s in doc.styles:
        if not s.name.lower().startswith("toc"):
            continue
        try:
            s.font.name = "Times New Roman"
            s.font.size = Pt(14)
            s.font.bold = False
            s.font.color.rgb = RGBColor(0, 0, 0)
            p = s.paragraph_format
            p.first_line_indent = Cm(0)
            p.line_spacing = 1.5
            p.space_after = Pt(0)
            p.tab_stops.add_tab_stop(Cm(W), WD_TAB_ALIGNMENT.RIGHT, WD_TAB_LEADER.DOTS)
        except Exception:
            pass


def enable_update_fields(doc):
    el = doc.settings.element.find(qn("w:updateFields"))
    if el is None:
        el = OxmlElement("w:updateFields")
        doc.settings.element.append(el)
    el.set(qn("w:val"), "true")


# ---------------- поля ----------------
def _run(el):
    r = OxmlElement("w:r")
    r.append(el)
    return r


def _fld(kind, dirty=False):
    f = OxmlElement("w:fldChar")
    f.set(qn("w:fldCharType"), kind)
    if dirty:
        f.set(qn("w:dirty"), "true")
    return f


def _instr(text):
    i = OxmlElement("w:instrText")
    i.set(qn("xml:space"), "preserve")
    i.text = text
    return i


def simple_field(p, instr, ph="1"):
    f = OxmlElement("w:fldSimple")
    f.set(qn("w:instr"), instr)
    r = OxmlElement("w:r")
    t = OxmlElement("w:t")
    t.text = ph
    r.append(t)
    f.append(r)
    p._p.append(f)


def toc_entry(p, text, level=1):
    p._p.append(_run(_fld("begin")))
    p._p.append(_run(_instr(f' TC "{text}" \\l {level} ')))
    p._p.append(_run(_fld("end")))


def toc_field(p):
    p._p.append(_run(_fld("begin", dirty=True)))
    p._p.append(_run(_instr(' TOC \\f \\h \\z ')))
    p._p.append(_run(_fld("separate")))
    t = OxmlElement("w:t")
    t.text = "Содержание собирается автоматически при открытии документа"
    p._p.append(_run(t))
    p._p.append(_run(_fld("end")))


# ---------------- абзацы ----------------
def para(doc, text="", bold=False, align=None, indent=None, style=None):
    p = doc.add_paragraph(style=style) if style else doc.add_paragraph()
    if align is not None:
        p.alignment = align
    if indent is not None:
        p.paragraph_format.first_line_indent = Cm(indent)
    if text:
        p.add_run(text).bold = bold
    return p


def set_text(p, text):
    runs = p.runs
    if not runs:
        p.add_run(text)
        return
    runs[0].text = text
    for r in runs[1:]:
        r._element.getparent().remove(r._element)


def strip_hf(section):
    sp = section._sectPr
    for tag in ("w:footerReference", "w:headerReference"):
        for el in sp.findall(qn(tag)):
            sp.remove(el)
    for tag in ("w:titlePg", "w:pgNumType"):
        el = sp.find(qn(tag))
        if el is not None:
            sp.remove(el)
    section.different_first_page_header_footer = False


def clean_hf(hf):
    for t in list(hf.tables):
        t._tbl.getparent().remove(t._tbl)
    for p in list(hf.paragraphs)[1:]:
        p._p.getparent().remove(p._p)
    if hf.paragraphs:
        for ch in list(hf.paragraphs[0]._p):
            if ch.tag != qn("w:pPr"):
                hf.paragraphs[0]._p.remove(ch)


# ---------------- титул ----------------
def _is_filler(el):
    text = "".join(el.itertext()).strip()
    if text:
        return False
    return True


def _strip_breaks(el):
    for br in el.findall(".//" + qn("w:br")):
        if br.get(qn("w:type")) == "page":
            br.getparent().remove(br)
    pPr = el.find(qn("w:pPr"))
    if pPr is not None:
        for tag in ("w:sectPr", "w:pageBreakBefore"):
            e = pPr.find(qn(tag))
            if e is not None:
                pPr.remove(e)


def clone_title(doc, lab, topic):
    raw, found = [], False
    for p in doc.paragraphs:
        if p.text.strip().upper() == "СОДЕРЖАНИЕ":
            found = True
            break
        raw.append(copy.deepcopy(p._p))
    if not found or not raw:
        raise SystemExit("В эталоне не найден титул до СОДЕРЖАНИЕ")

    for el in raw:
        _strip_breaks(el)
    while raw and _is_filler(raw[-1]):
        raw.pop()
    if not raw:
        raise SystemExit("Титул эталона пуст после очистки")

    body = doc.element.body
    sect = body.find(qn("w:sectPr"))
    for ch in list(body):
        if ch is not sect:
            body.remove(ch)

    harden(doc)

    for el in raw:
        body.insert(list(body).index(sect), el)

    patched = {"lab": False, "topic": False}
    for p in doc.paragraphs[:len(raw)]:
        t = p.text
        if re.search(r"Лабораторная\s+работа\s*№", t):
            set_text(p, re.sub(r"№\s*\d+", f"№{lab}", t))
            patched["lab"] = True
        elif t.strip().startswith("на тему"):
            set_text(p, re.sub(r"«[^»]*»", f"«{topic}»", t))
            patched["topic"] = True
    if not all(patched.values()):
        raise SystemExit(f"Не пропатчены поля титула: {patched}")


# ---------------- блоки ----------------
def add_table(doc, caption, rows):
    cap = para(doc, caption, align=WD_ALIGN_PARAGRAPH.RIGHT, indent=0)
    cap.paragraph_format.space_after = Pt(6)
    ncol = len(rows[0])
    t = doc.add_table(rows=len(rows), cols=ncol)
    t.style = "Table Grid"
    t.autofit = False
    widths = [Cm(5.0), Cm(W - 5.0)] if ncol == 2 else [Cm(W / ncol)] * ncol
    for ri, row in enumerate(rows):
        trPr = t.rows[ri]._tr.get_or_add_trPr()
        trPr.append(OxmlElement("w:cantSplit"))
        if ri == 0:
            trPr.append(OxmlElement("w:tblHeader"))
        for ci, val in enumerate(row):
            cell = t.cell(ri, ci)
            cell.width = widths[ci]
            cell.text = ""
            cp = cell.paragraphs[0]
            cp.paragraph_format.first_line_indent = Cm(0)
            cp.paragraph_format.line_spacing = 1.0
            cp.paragraph_format.space_after = Pt(0)
            cp.alignment = (WD_ALIGN_PARAGRAPH.CENTER if ri == 0
                            else WD_ALIGN_PARAGRAPH.LEFT)
            r = cp.add_run(str(val))
            r.font.name = "Times New Roman"
            r.font.size = Pt(TABLE_PT)
            r.bold = (ri == 0)
            force_font(r._element.get_or_add_rPr(), "Times New Roman", TABLE_PT * 2)


def add_figure(doc, num, blk, base):
    para(doc, blk["before"])
    ip = para(doc, "", align=WD_ALIGN_PARAGRAPH.CENTER, indent=0)
    path = (base / blk["img"]).resolve()
    missing = None
    if path.exists():
        pic = ip.add_run().add_picture(str(path))
        limit = Cm(W)
        if pic.width > limit:
            ratio = limit / pic.width
            pic.height = int(pic.height * ratio)
            pic.width = limit
    else:
        ip.add_run(f"[СКРИНШОТ: {blk['img']}]").bold = True
        missing = blk["img"]
    cp = para(doc, f"Рисунок {num} – {blk['caption']}",
              align=WD_ALIGN_PARAGRAPH.CENTER, indent=0)
    cp.paragraph_format.line_spacing = 1.0
    cp.paragraph_format.space_after = Pt(12)
    para(doc, blk["after"])
    return missing


# ---------------- сборка ----------------
REPO_URL = "https://github.com/goloshumovmisha2005-design/go_labs"


def add_hyperlink(paragraph, url, text=None):
    """Настоящий hyperlink в docx, чёрный, без подчёркивания (ГОСТ: цвет чёрный)."""
    from docx.oxml import OxmlElement
    from docx.oxml.ns import qn
    rid = paragraph.part.relate_to(
        url,
        "http://schemas.openxmlformats.org/officeDocument/2006/relationships/hyperlink",
        is_external=True)
    link = OxmlElement("w:hyperlink")
    link.set(qn("r:id"), rid)
    run = OxmlElement("w:r")
    rpr = OxmlElement("w:rPr")
    fonts = OxmlElement("w:rFonts")
    for a in ("w:ascii", "w:hAnsi", "w:cs"):
        fonts.set(qn(a), "Times New Roman")
    rpr.append(fonts)
    sz = OxmlElement("w:sz"); sz.set(qn("w:val"), "28"); rpr.append(sz)
    color = OxmlElement("w:color"); color.set(qn("w:val"), "000000"); rpr.append(color)
    run.append(rpr)
    t = OxmlElement("w:t"); t.text = text or url
    run.append(t)
    link.append(run)
    paragraph._p.append(link)


def append_repo_links(doc, facts, lab):
    """Раздел со ссылками. Вызывать после тела ХОД РАБОТЫ, до ВЫВОДА."""
    n = f"{lab:02d}"
    get = lambda k: (facts.get(k) or {}).get("value")
    repo = get("repo.url") or REPO_URL
    commit = get(f"lr{n}.commit")
    tag = get(f"lr{n}.tag") or f"lab{n}"

    h = doc.add_paragraph("Ссылки на репозиторий")
    h.style = doc.styles["Heading 2"]

    rows = [("Репозиторий", repo)]
    if commit:
        rows.append((f"Коммит {commit[:12]}", f"{repo}/commit/{commit}"))
    rows.append((f"Тег {tag}", f"{repo}/tree/{tag}"))
    rows.append(("Все теги", f"{repo}/tags"))

    for label, url in rows:
        p = doc.add_paragraph()
        p.paragraph_format.first_line_indent = Cm(1.25)
        p.paragraph_format.line_spacing = 1.5
        r = p.add_run(label + ": ")
        r.font.name = "Times New Roman"
        r.font.size = Pt(14)
        add_hyperlink(p, url)

    if not commit:
        w = doc.add_paragraph()
        w.paragraph_format.first_line_indent = Cm(1.25)
        rw = w.add_run("[ИЗМЕРИТЬ: lr%s.commit] — хеш коммита не получен" % n)
        rw.font.name = "Times New Roman"
        rw.font.size = Pt(14)

    return {"repo_links": True, "commit_link": bool(commit)}


def build(spec, ref_path, out_dir):
    ref_path = Path(ref_path)
    if not ref_path.exists():
        raise SystemExit(f"НЕТ ЭТАЛОНА: {ref_path}")
    doc = Document(str(ref_path))
    lab = spec["lab"]
    topic = spec["meta"]["topics"][str(lab)]
    clone_title(doc, lab, topic)

    s0 = doc.sections[0]
    strip_hf(s0)

    h = para(doc, "СОДЕРЖАНИЕ", bold=True, align=WD_ALIGN_PARAGRAPH.CENTER, indent=0)
    h.paragraph_format.page_break_before = True
    tp = doc.add_paragraph()
    tp.paragraph_format.first_line_indent = Cm(0)
    tp.paragraph_format.line_spacing = 1.5
    toc_field(tp)

    doc.add_section(WD_SECTION.NEW_PAGE)
    s1 = doc.sections[-1]
    s1.different_first_page_header_footer = False
    s1.footer.is_linked_to_previous = False
    s1.header.is_linked_to_previous = False
    clean_hf(s1.header)
    clean_hf(s1.footer)
    el = s1._sectPr.find(qn("w:pgNumType"))
    if el is not None:
        s1._sectPr.remove(el)
    fp = s1.footer.paragraphs[0]
    fp.alignment = WD_ALIGN_PARAGRAPH.CENTER
    fp.paragraph_format.first_line_indent = Cm(0)
    simple_field(fp, "PAGE \\* MERGEFORMAT", "3")

    p = doc.add_paragraph()
    p.add_run("Цель работы:  ").bold = True
    p.add_run(spec["goal"])
    toc_entry(p, "Цель работы")

    p = para(doc, "Задачи работы:", bold=True)
    toc_entry(p, "Задачи работы")
    for i, t in enumerate(spec["tasks"], 1):
        para(doc, f"{i}. {t}")

    h = doc.add_heading("ХОД РАБОТЫ", level=1)
    toc_entry(h, "ХОД РАБОТЫ")
    para(doc, spec["intro"])

    fig = tbl = 0
    missing = []
    base = Path(spec.get("base", "."))
    for b in spec["blocks"]:
        k = b["kind"]
        if k == "h2":
            doc.add_heading(b["text"], level=2)
        elif k == "p":
            para(doc, b["text"])
        elif k == "code":
            for ln in b["lines"]:
                para(doc, ln if ln else " ", style="Listing")
        elif k == "table":
            tbl += 1
            add_table(doc, b["caption"], b["rows"])
        elif k == "fig":
            fig += 1
            m = add_figure(doc, fig, b, base)
            if m:
                missing.append(m)
        elif k == "qa":
            for i, (q, a) in enumerate(b["items"], 1):
                para(doc, f"{i}. {q}", bold=True)
                para(doc, a)
        else:
            raise SystemExit(f"Неизвестный тип блока: {k}")

    append_repo_links(doc, (spec.get("_facts") or {}).get("facts", {}), lab)

    h = doc.add_heading("ВЫВОД", level=1)
    toc_entry(h, "ВЫВОД")
    for t in spec["conclusion"]:
        para(doc, t)

    for s in doc.sections:
        s.top_margin = s.bottom_margin = Cm(2)
        s.left_margin = Cm(3)
        s.right_margin = Cm(1.5)

    enable_update_fields(doc)

    m = spec["meta"]
    out = Path(out_dir).expanduser()
    out.mkdir(parents=True, exist_ok=True)
    name = f"{m['surname']}_{m['initials']}_ЛР{lab}_{m['group']}_{m['suffix']}_отчет.docx"
    target = out / name
    try:
        doc.save(target)
    except PermissionError:
        alt = target.with_name(target.stem + "_" + time.strftime("%H%M%S") + target.suffix)
        doc.save(alt)
        print(f"ВНИМАНИЕ: {target.name} занят. Записано в {alt.name}")
        target = alt
    return target, fig, tbl, missing


# ---------------- самопроверка ----------------
def verify(path, nfig, ntbl):
    d = Document(str(path))
    seq = []
    for ch in d.element.body:
        if ch.tag == qn("w:p"):
            pPr = ch.find(qn("w:pPr"))
            jc = pPr.find(qn("w:jc")) if pPr is not None else None
            seq.append(("p", "".join(ch.itertext()),
                        jc.get(qn("w:val")) if jc is not None else None))
        elif ch.tag == qn("w:tbl"):
            seq.append(("tbl", "", None))

    heads = [p.text for p in d.paragraphs if p.style.name == "Heading 1"]
    caps = [p.text for p in d.paragraphs if re.match(r"^Рисунок \d+ – ", p.text)]
    nums = [int(re.search(r"\d+", c).group()) for c in caps]

    tbl_caps_ok = all(
        i > 0 and seq[i - 1][0] == "p"
        and seq[i - 1][1].startswith("Таблица")
        and seq[i - 1][2] == "right"
        for i, (k, _, _) in enumerate(seq) if k == "tbl")

    sizes = set()
    for t in d.tables:
        for row in t.rows:
            for c in row.cells:
                for p in c.paragraphs:
                    for r in p.runs:
                        if r.font.size is not None:
                            sizes.add(r.font.size.pt)

    links_ok = 0
    for i, (k, txt, _) in enumerate(seq):
        if k == "p" and re.match(r"^Рисунок \d+ – ", txt):
            n = int(re.search(r"\d+", txt).group())
            before = seq[i - 2][1] if i >= 2 else ""
            after = seq[i + 1][1] if i + 1 < len(seq) else ""
            if f"рисунке {n}" in before and f"рисунка {n}" in after:
                links_ok += 1

    body_xml = d.element.body.xml
    txt = "\n".join(p.text for p in d.paragraphs)
    s0xml = d.sections[0]._sectPr.xml
    return {
        "разделы": heads,
        "порядок_верный": heads == ["ХОД РАБОТЫ", "ВЫВОД"],
        "дублей_заголовков": len(heads) != len(set(heads)),
        "рисунков": nfig,
        "подписей_рисунков": len(caps),
        "нумерация_сквозная": nums == list(range(1, len(caps) + 1)),
        "ссылка_до_и_вывод_после": links_ok == len(caps),
        "таблиц": ntbl,
        "подписи_таблиц_справа_над": tbl_caps_ok,
        "шрифт_таблиц": sorted(sizes),
        "поле_TOC": " TOC " in body_xml,
        "записей_TC": body_xml.count(" TC "),
        "автообновление_полей": "updateFields" in d.settings.element.xml,
        "колонтитул_титула_убран": "footerReference" not in s0xml,
        "Calibri_в_стилях": "Calibri" in d.styles.element.xml,
        "точка_в_подписи_рисунка": any(c.rstrip().endswith(".") for c in caps),
        "repo_links": "Ссылки на репозиторий" in txt,
        "commit_link": "/commit/" in body_xml,
        "незаполненных_маркеров": len(MARK.findall(txt)),
        "плейсхолдеров_скриншотов": txt.count("[СКРИНШОТ:"),
        "секций": len(d.sections),
    }


# ---------------- пакетный режим ----------------
def discover_specs():
    d = Path(__file__).resolve().parent
    if str(d) not in sys.path:
        sys.path.insert(0, str(d))
    found = {}
    for p in sorted(d.glob("spec_lr*.py")):
        m = re.fullmatch(r"spec_lr(\d+)\.py", p.name)
        if m:
            found[int(m.group(1))] = p.stem
    return dict(sorted(found.items()))


def build_all(ref, out_dir, facts_path=None, only=None):
    found = discover_specs()
    if only:
        want = {int(x) for x in only.split(",") if x.strip()}
        found = {k: v for k, v in found.items() if k in want}
    if not found:
        raise SystemExit("В scripts/ нет ни одного spec_lr*.py")

    facts = None
    if facts_path:
        facts = json.loads(Path(facts_path).read_text(encoding="utf-8"))

    rows, failed = [], []
    for lab, modname in found.items():
        try:
            spec = importlib.import_module(modname).SPEC
            if facts:
                spec = walk_spec(spec, facts)
            spec["_facts"] = facts or {}
            sp = Path(spec.get("base", f"labs/lab{lab:02d}")) / "spec.json"
            sp.parent.mkdir(parents=True, exist_ok=True)
            sp.write_text(json.dumps(spec, ensure_ascii=False, indent=2), encoding="utf-8")
            target, nf, nt, miss = build(spec, ref, out_dir)
            v = verify(target, nf, nt)
            bad = [k for k in ("порядок_верный", "нумерация_сквозная",
                               "подписи_таблиц_справа_над", "ссылка_до_и_вывод_после",
                               "поле_TOC", "автообновление_полей",
                               "колонтитул_титула_убран", "repo_links", "commit_link")
                   if v.get(k) is False]
            if v.get("дублей_заголовков") or v.get("Calibri_в_стилях") \
                    or v.get("точка_в_подписи_рисунка"):
                bad.append("формат")
            if v.get("шрифт_таблиц") and v["шрифт_таблиц"] != [TABLE_PT]:
                bad.append("шрифт_таблиц")
            if v.get("записей_TC", 0) != 4:
                bad.append("TC")
            rows.append((lab, "OK" if not bad else "CHECK", nf, nt, len(miss),
                         v.get("незаполненных_маркеров", 0), ",".join(bad) or "—"))
            if bad:
                failed.append(lab)
        except (SystemExit, Exception) as e:
            rows.append((lab, "FAIL", 0, 0, 0, 0, f"{type(e).__name__}: {e}"[:70]))
            failed.append(lab)

    print(f"{'ЛР':>3} {'итог':<6} {'рис':>4} {'таб':>4} {'доснять':>8} {'маркеров':>9}  замечание")
    for r in rows:
        print(f"{r[0]:>3} {r[1]:<6} {r[2]:>4} {r[3]:>4} {r[4]:>8} {r[5]:>9}  {r[6]}")
    missing = [n for n in range(1, 18) if n not in found]
    if missing:
        print("НЕТ СПЕК:", ", ".join(f"lab{n:02d}" for n in missing))
    print("КАТАЛОГ:", Path(out_dir).expanduser().resolve())
    return failed


def init_spec(path, lab):
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    mod = None
    for name in (f"spec_lr{lab:02d}", f"spec_lr{lab}"):
        try:
            mod = importlib.import_module(name)
            break
        except ImportError:
            continue
    if mod is None:
        raise SystemExit(f"Нет модуля spec_lr{lab:02d}.py или spec_lr{lab}.py в scripts/")
    p = Path(path)
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(json.dumps(mod.SPEC, ensure_ascii=False, indent=2), encoding="utf-8")
    print("SPEC:", p)


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--spec")
    ap.add_argument("--init-spec")
    ap.add_argument("--lab", type=int)
    ap.add_argument("--all", action="store_true")
    ap.add_argument("--only")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--facts")
    ap.add_argument("--ref", default="docs/report-template/эталон.docx")
    ap.add_argument("--out-dir", default="~/reports")
    a = ap.parse_args()

    if a.list:
        found = discover_specs()
        for lab, name in found.items():
            print(f"lab{lab:02d}  {name}.py")
        missing = [n for n in range(1, 18) if n not in found]
        if missing:
            print("НЕТ:", ", ".join(f"lab{n:02d}" for n in missing))
    elif a.all or a.only:
        sys.exit(1 if build_all(a.ref, a.out_dir, a.facts, a.only) else 0)
    elif a.init_spec:
        if a.lab is None:
            ap.error("--init-spec требует --lab N")
        init_spec(a.init_spec, a.lab)
    elif a.spec:
        spec = json.loads(Path(a.spec).read_text(encoding="utf-8"))
        if a.facts:
            spec = walk_spec(spec, json.loads(Path(a.facts).read_text(encoding="utf-8")))
            spec["_facts"] = json.loads(Path(a.facts).read_text(encoding="utf-8"))
        t, nf, nt, miss = build(spec, a.ref, a.out_dir)
        print("FILE:", t)
        print(json.dumps(verify(t, nf, nt), ensure_ascii=False, indent=2))
        if miss:
            print("ДОСНЯТЬ:", ", ".join(miss))
    else:
        ap.error("нужен --all, --only, --list, --spec или --init-spec")
