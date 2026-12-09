#!/usr/bin/env python3
"""Independent reference check of the 1.2-utkast fixtures. Not normative, not shipped."""
import json, glob, re, sys
from decimal import Decimal
from datetime import datetime, timedelta, date, time as dtime
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

MISSING = object()
fails = 0


def eq(a, b):
    if isinstance(a, bool) or isinstance(b, bool):
        return a is b or a == b and type(a) == type(b)
    if isinstance(a, (int, float, Decimal)) and isinstance(b, (int, float, Decimal)):
        return abs(float(a) - float(b)) < 1e-9
    if isinstance(a, dict) and isinstance(b, dict):
        return a.keys() == b.keys() and all(eq(a[k], b[k]) for k in a)
    if isinstance(a, list) and isinstance(b, list):
        return len(a) == len(b) and all(eq(x, y) for x, y in zip(a, b))
    return a == b


def compare(name, actual, expect):
    global fails
    for k, v in expect.items():
        got = actual.get(k, MISSING)
        if k == "fields":
            for fk, fv in v.items():
                if not eq(got.get(fk, None), fv):
                    fails += 1
                    print(f"FAIL {name}: fields.{fk} = {got.get(fk)!r}, expected {fv!r}")
            continue
        if got is MISSING or not eq(got, v):
            fails += 1
            print(f"FAIL {name}: {k} = {None if got is MISSING else got!r}, expected {v!r}")


def unwrap(sk):
    (name, body), = sk.items()
    return name, body


# ------------------------------------------------------------------ TimeInput subset
HHMM = re.compile(r"^([01]\d|2[0-3]):[0-5]\d$")


def mins(s):
    return int(s[:2]) * 60 + int(s[3:])


def ti_bounds(body, values):
    res = {"min": None, "max": None, "notLoaded": [], "errors": []}
    for side in ("min", "max"):
        lit = body.get(side)
        lit = lit if isinstance(lit, str) and HHMM.match(lit) else None
        kp = body.get(side + "Keypath")
        if kp is None:
            res[side] = lit
            continue
        if kp not in values:
            res["notLoaded"].append(kp)
            continue
        v = values[kp]
        if v is None:
            res[side] = lit
        elif isinstance(v, str) and HHMM.match(v):
            res[side] = v
        else:
            res["errors"].append("invalid" + side.capitalize() + "KeypathValue")
    if res["min"] and res["max"] and mins(res["min"]) > mins(res["max"]):
        res["errors"].append("minGreaterThanMax")
    return res


def ti_source(body, source, values):
    if source is MISSING:
        return "notLoaded"
    if source is None:
        return "empty"
    if not (isinstance(source, str) and HHMM.match(source)):
        return "invalid"
    b = ti_bounds(body, values)
    step = body.get("minuteStep", 1)
    if b["min"] and mins(source) < mins(b["min"]):
        return "invalid"
    if b["max"] and mins(source) > mins(b["max"]):
        return "invalid"
    if mins(source) % 60 % step:
        return "invalid"
    return "valid"


def ti_confirm(body, cand, values, source_state, j_rule):
    b = ti_bounds(body, values)
    if b["errors"]:
        return {"accepted": False, "error": "configuration"}
    if b["notLoaded"]:
        return {"accepted": False, "error": "boundsNotLoaded"}
    if cand is None:
        if j_rule and source_state == "notLoaded":
            return {"accepted": False, "error": "sourceNotLoaded"}
        if not body.get("allowsEmpty", False):
            return {"accepted": False, "error": "emptyNotAllowed"}
        return {"accepted": True, "target": body.get("actionKeypath", body["keypath"]), "payload": None}
    if not HHMM.match(cand):
        return {"accepted": False, "error": "invalidFormat"}
    if b["min"] and mins(cand) < mins(b["min"]):
        return {"accepted": False, "error": "belowMin"}
    if b["max"] and mins(cand) > mins(b["max"]):
        return {"accepted": False, "error": "aboveMax"}
    return {"accepted": True, "target": body.get("actionKeypath", body["keypath"]), "payload": cand}


def run_reads(c):
    _, body = unwrap(c["skeleton"])
    values, source = {}, MISSING
    for r in c["reads"]:  # every read replaces what is known; nothing is remembered
        values = dict(r.get("values", {}))
        source = r["source"] if "source" in r else MISSING
        if "sourceError" in r:  # a failed read is not loaded, whatever was read before (2.4a)
            source = MISSING
    st = ti_source(body, source, values)
    out = {"sourceState": st}
    if "candidate" in c:
        out.update(ti_confirm(body, c["candidate"], values, st, True))
    return out


READ_ERRORS = {"denied", "timeout", "closed"}


def run_source(c):
    # Only the read-error cases of 1.2 use kind "source"; the 1.1 rules otherwise apply.
    name, body = unwrap(c["skeleton"])
    if "sourceError" in c:
        assert c["sourceError"] in READ_ERRORS, c["sourceError"]
        return {"state": "notLoaded"}
    assert name == "TimeInput", "run_source without sourceError covers TimeInput only"
    return {"state": ti_source(body, c["source"] if "source" in c else MISSING, {})}


# ------------------------------------------------------------------ Picker
def label_of(v, olk=None):
    if olk and isinstance(v, dict) and v.get(olk) is not None:
        v = v[olk]
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (int, float, str)):
        return str(v)
    if isinstance(v, dict):
        for k in ("title", "name", "label", "id"):
            if isinstance(v.get(k), (str, int, float)):
                return str(v[k])
        return "Object"
    return str(v)


def picker_target(b):
    return b.get("selectionActionKeypath") or b.get("selectionStateKeypath")


def picker_decode(sk):
    name, b = unwrap(sk)
    if name == "Picker" and b.get("kind") == "time":
        return {"element": "TimeInput", "fields": {"keypath": b["keypath"], "confirmTarget": b.get("actionKeypath", b["keypath"])}, "configurationErrors": []}
    ps = b.get("presentationStyle")
    ps = ps if ps in ("menu", "segmented") else "menu"
    return {"element": "Picker", "fields": {
        "presentationStyle": ps, "allowsEmptySelection": b.get("allowsEmptySelection", True),
        "selectionMode": "single", "confirmTarget": picker_target(b),
        "optionLabels": [label_of(r, b.get("optionLabelKeypath")) for r in b.get("elements", [])]}}


def sel_value(b, row):
    if b.get("selectionPayloadMode") == "item_id":
        return row[b["selectionValueKeypath"]]
    return row


def picker_tap(c):
    b = unwrap(c["skeleton"])[1]
    rows = c.get("rows", b.get("elements", []))
    cur, tap = c.get("selectedIndex"), c["tapped"]
    seg = b.get("presentationStyle") == "segmented"
    empty_ok = b.get("allowsEmptySelection", True)
    target = picker_target(b)
    if not target:
        return {"sent": False}
    if tap is not None and not (0 <= tap < len(rows)):
        return {"sent": False}
    if tap is None:
        if seg or not empty_ok or cur is None:
            return {"sent": False}
        new = None
    elif tap == cur:
        if seg and empty_ok:
            new = None
        else:
            return {"sent": False}
    else:
        new = tap
    if new is None:
        p = {"selectionMode": "single", "trigger": "deselect", "selectedIndex": None, "selected": None}
    else:
        p = {"selectionMode": "single", "trigger": "select", "selectedIndex": new, "selected": sel_value(b, rows[new])}
    return {"sent": True, "target": target, "payload": p}


def picker_state(c):
    b = unwrap(c["skeleton"])[1]
    rows = c.get("rows", b.get("elements", []))
    if "state" not in c:
        return {"state": "notLoaded", "selectedIndex": None}
    s = c["state"]
    if s is None:
        return {"state": "empty", "selectedIndex": None}
    if isinstance(s, dict) and isinstance(s.get("selectedIndex"), int) and not isinstance(s.get("selectedIndex"), bool):
        i = s["selectedIndex"]
        return {"state": "selected", "selectedIndex": i} if 0 <= i < len(rows) else {"state": "unmatched", "selectedIndex": None}
    if isinstance(s, dict) and "selected" in s:
        v = s["selected"]
    elif isinstance(s, dict) and "selectedIndex" in s:
        return {"state": "unmatched", "selectedIndex": None}
    else:
        v = s
    if v is None:
        return {"state": "empty", "selectedIndex": None}
    for i, r in enumerate(rows):
        if sel_value(b, r) == v:
            return {"state": "selected", "selectedIndex": i}
    return {"state": "unmatched", "selectedIndex": None}


# ------------------------------------------------------------------ calendar
OFFSET = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2})?(Z|[+-]\d{2}:\d{2})$")
DATEONLY = re.compile(r"^\d{4}-\d{2}-\d{2}$")


def calendar_day(c):
    spec, ctx = c["spec"], c.get("context", {})
    diags = []
    display = spec.get("display", {})
    layout = "timeAxis" if display.get("layout") == "timeAxis" else "list"
    tzname = spec.get("timezone")
    try:
        tz = ZoneInfo(tzname) if tzname else ZoneInfo(ctx.get("userTimeZone", "UTC"))
    except (ZoneInfoNotFoundError, ValueError):
        diags.append("invalidTimezone")
        tz = ZoneInfo(ctx.get("userTimeZone", "UTC"))
    ds, de = display.get("dayStartHour", 0), display.get("dayEndHour", 24)
    if not (isinstance(ds, int) and isinstance(de, int) and 0 <= ds <= 23 and 1 <= de <= 24 and ds < de):
        diags.append("invalidDayHours")
        ds, de = 0, 24
    slot = display.get("slotMinutes", 30)
    if not (isinstance(slot, int) and slot > 0 and 60 % slot == 0):
        diags.append("invalidSlotMinutes")
        slot = 30
    day = date.fromisoformat(spec["range"]["startAt"][:10])
    day_start = datetime.combine(day, dtime(0), tz)
    day_end = datetime.combine(day + timedelta(days=1), dtime(0), tz)

    def wall(dt):
        l = dt.astimezone(tz)
        if l.date() < day:
            return 0
        if l.date() > day:
            return 1440
        return l.hour * 60 + l.minute

    items, allday = [], []
    for idx, o in enumerate(spec.get("occurrences", [])):
        s = o.get("startAt")
        if o.get("isAllDay") is True or (isinstance(s, str) and DATEONLY.match(s)):
            if s[:10] == day.isoformat():
                allday.append(o["id"])
            continue
        if not (isinstance(s, str) and OFFSET.match(s)):
            diags.append("invalidOccurrence")
            continue
        st = datetime.fromisoformat(s.replace("Z", "+00:00"))
        e = o.get("endAt")
        en = None
        if isinstance(e, str) and OFFSET.match(e):
            en = datetime.fromisoformat(e.replace("Z", "+00:00"))
            if en <= st:
                diags.append("endNotAfterStart")
                en = None
        if en is None:  # 9.4 (Kjetil 9.12): no end lasts to the end of the shown day, 24:00 in its zone
            en = day_end
            if st >= day_end:
                continue
        if en <= day_start or st >= day_end:
            continue
        cont = None
        if st < day_start:
            cont = "before"
        if en > day_end:
            cont = "after"
        items.append({"id": o["id"], "s": wall(st), "e": wall(en), "idx": idx, "cont": cont, "raw": o})
    a0 = min([ds * 60] + [i["s"] // 60 * 60 for i in items])
    a1 = max([de * 60] + [-(-i["e"] // 60) * 60 for i in items])
    order = sorted(items, key=lambda i: (i["s"], -i["e"], i["idx"]))
    colend = []
    for it in order:
        for k, end in enumerate(colend):
            if end <= it["s"]:
                it["col"] = k
                colend[k] = it["e"]
                break
        else:
            it["col"] = len(colend)
            colend.append(it["e"])
    # groups
    groups, cur, cur_end = [], [], -1
    for it in order:
        if cur and it["s"] >= cur_end:
            groups.append(cur)
            cur, cur_end = [], -1
        cur.append(it)
        cur_end = max(cur_end, it["e"])
    if cur:
        groups.append(cur)
    for g in groups:
        n = max(i["col"] for i in g) + 1
        for i in g:
            i["cols"] = n
    # NB: column reuse across groups must restart per group
    blocks = []
    for it in sorted(items, key=lambda i: (i["s"], -i["e"], i["idx"])):
        b = {"id": it["id"], "startMinute": it["s"], "endMinute": it["e"], "column": it["col"], "columns": it["cols"]}
        if it["cont"]:
            b["continues"] = it["cont"]
        blocks.append(b)
    # nonexistent wall-clock ranges
    gaps, m = [], 0
    while m < 1440:
        naive = datetime.combine(day, dtime(m // 60, m % 60))
        aware = naive.replace(tzinfo=tz)
        back = aware.astimezone(ZoneInfo("UTC")).astimezone(tz).replace(tzinfo=None)
        if back != naive:
            if gaps and gaps[-1][1] == m:
                gaps[-1][1] = m + 1
            else:
                gaps.append([m, m + 1])
        m += 1
    out = {"layout": layout, "axisStartMinute": a0, "axisEndMinute": a1, "blocks": blocks, "allDay": allday,
           "diagnostics": diags, "nonexistentRanges": gaps}
    tap = c.get("tap")

    def occ_payload(it):
        o = it["raw"]
        p = {"trigger": "visualization", "visualizationKind": "calendar", "interaction": "occurrence",
             "index": it["idx"], "item": o, "occurrence": o, "id": o["id"], "label": o.get("title")}
        return p

    if tap and "occurrence" in tap:
        out["payload"] = occ_payload(next(i for i in items if i["id"] == tap["occurrence"]))
    elif tap and "slot" in tap:
        sm = mins(tap["slot"])
        cover = [i for i in order if i["s"] <= sm and i["e"] >= sm + slot]
        if cover:
            out["payload"] = occ_payload(cover[0])
        else:
            naive = datetime.combine(day, dtime(sm // 60, sm % 60))
            aware = naive.replace(tzinfo=tz)
            if aware.astimezone(ZoneInfo("UTC")).astimezone(tz).replace(tzinfo=None) != naive:
                out["payload"] = None
                diags.append("nonexistentLocalTime")
            else:
                aware = naive.replace(tzinfo=tz, fold=0)
                end = (aware.astimezone(ZoneInfo("UTC")) + timedelta(minutes=slot)).astimezone(tz)
                out["payload"] = {"trigger": "visualization", "visualizationKind": "calendar", "interaction": "slot",
                                  "startAt": aware.isoformat(), "endAt": end.isoformat()}
    return out


# ------------------------------------------------------------------ scroll
def scroll_target(c):
    name, b = unwrap(c["skeleton"])
    values = c.get("values", {})
    kp = b.get("scrollTargetKeypath")
    if c.get("remembered") or kp not in values or values[kp] is None:
        return {"target": None, "diagnostics": []}
    want = values[kp]
    if not isinstance(want, str):
        return {"target": None, "diagnostics": ["invalidScrollTarget"]}
    if name == "List":
        mods = c.get("rowModifiers", {})
        for i, row in enumerate(c.get("rows", [])):
            sid = row.get(mods["scrollIDKeypath"]) if "scrollIDKeypath" in mods else mods.get("scrollID")
            if sid == want:
                return {"target": {"row": i}, "diagnostics": []}
        return {"target": None, "diagnostics": ["targetNotFound"]}

    def walk(elements, path):
        for i, el in enumerate(elements):
            (_, body), = el.items()
            if body.get("modifiers", {}).get("scrollID") == want:
                return path + [i]
            found = walk(body.get("elements", []), path + [i])
            if found:
                return found
        return None

    p = walk(b.get("elements", []), [])
    return {"target": {"path": p}, "diagnostics": []} if p else {"target": None, "diagnostics": ["targetNotFound"]}


# ------------------------------------------------------------------ stepper
def num(v):
    return Decimal(repr(v)) if isinstance(v, float) else Decimal(v)


def short(d):
    d = d.normalize()
    s = format(d, "f")
    return "0" if s in ("-0", "0") else s


def stepper(c):
    name, b = unwrap(c["skeleton"])
    for f in ("step", "min", "max"):
        if f in b and not isinstance(b[f], (int, float)):
            return {"element": "Unsupported", "elementType": name}
    errs = []
    step = num(b.get("step", 1))
    mn = num(b["min"]) if "min" in b else None
    mx = num(b["max"]) if "max" in b else None
    if step <= 0:
        errs.append("invalidStep")
    if mn is not None and mx is not None and mn > mx:
        errs.append("minGreaterThanMax")
    target = b.get("actionKeypath", b["keypath"])
    if c["kind"] == "decode":
        return {"element": "Stepper", "fields": {"step": float(step), "min": b.get("min"), "max": b.get("max"), "confirmTarget": target},
                "configurationErrors": errs}
    if errs:
        return {"accepted": False, "reason": "configuration", "configurationErrors": errs}
    if "source" not in c:
        return {"accepted": False, "reason": "notLoaded"}
    src = c["source"]

    def clamp(v):
        if mn is not None and v < mn:
            v = mn
        if mx is not None and v > mx:
            v = mx
        return v

    if src is None or isinstance(src, bool) or not isinstance(src, (int, float)):
        start = mn if mn is not None else clamp(Decimal(0))
        return {"accepted": True, "target": target, "payloadText": short(start)}
    v = num(src)
    base = mn if mn is not None else Decimal(0)
    k = (v - base) / step
    on_grid = k == k.to_integral_value() and (mn is None or v >= mn) and (mx is None or v <= mx)
    up = c["direction"] == "up"
    if on_grid:
        nv = v + step if up else v - step
        if (mn is not None and nv < mn) or (mx is not None and nv > mx):
            return {"accepted": False, "reason": "atBound"}
    else:
        import math
        kk = (v - base) / step
        if up:
            n = kk.to_integral_value(rounding="ROUND_FLOOR") + 1
        else:
            n = kk.to_integral_value(rounding="ROUND_CEILING") - 1
        if mn is not None and n < 0:
            n = Decimal(0)
        nv = clamp(base + n * step)
    return {"accepted": True, "target": target, "payloadText": short(nv)}


# ------------------------------------------------------------------ inputMode
def input_mode(c):
    name, b = unwrap(c["skeleton"])
    m = b.get("inputMode")
    m = m if m in ("text", "decimal", "numeric", "tel", "email", "url") else "text"
    return {"element": name, "fields": {"inputMode": m}}


# ------------------------------------------------------------------ timer
def timer(c):
    _, b = unwrap(c["skeleton"])
    p = b["modifiers"]["presentation"]
    if p.get("kind") != "overlay":
        return {"closes": [], "diagnostics": []}
    secs = p.get("autoDismissSeconds")
    if not (isinstance(secs, (int, float)) and not isinstance(secs, bool) and secs > 0):
        return {"closes": [], "diagnostics": ["invalidAutoDismiss"]}
    if not p.get("closeActionKeypath"):
        return {"closes": [], "diagnostics": ["missingCloseAction"]}
    ev = sorted(c["events"], key=lambda e: e["at"])
    closes = []
    visible = paused_focus = paused_hover = assistive = False
    remaining, last, fired = None, 0, False
    t_events = ev + [{"at": c["until"], "event": "end"}]
    for e in t_events:
        # advance time
        if visible and not fired and not (paused_focus or paused_hover or assistive):
            if remaining - (e["at"] - last) <= 0:
                closes.append({"at": last + remaining, "target": p["closeActionKeypath"], "reason": "timeout"})
                fired = True
            else:
                remaining -= e["at"] - last
        last = e["at"]
        k = e["event"]
        if k == "shown":
            visible, remaining, fired = True, secs, False
        elif k == "hidden":
            visible = False
        elif k == "focusStart":
            paused_focus = True
        elif k == "focusEnd":
            paused_focus = False
        elif k == "hoverStart":
            paused_hover = True
        elif k == "hoverEnd":
            paused_hover = False
        elif k == "assistiveOn":
            assistive = True
    return {"closes": closes, "diagnostics": []}


RUN = {
    "reads": run_reads, "source": run_source, "pickerTap": picker_tap, "pickerState": picker_state, "calendarDay": calendar_day,
    "scrollTarget": scroll_target, "stepperTap": stepper, "presentationTimer": timer,
}
total = 0
for f in sorted(glob.glob(sys.argv[1] + "/*.json")):
    doc = json.load(open(f))
    for c in doc["cases"]:
        total += 1
        name = f.split("/")[-1] + ":" + c["name"]
        k = c["kind"]
        if k == "decode":
            nm = next(iter(c["skeleton"]))
            fn = {"Picker": picker_decode, "Stepper": lambda sk: stepper({"kind": "decode", "skeleton": sk}),
                  "TextField": lambda sk: input_mode({"skeleton": sk}), "TextArea": lambda sk: input_mode({"skeleton": sk})}[nm]
            actual = fn(c["skeleton"])
        else:
            actual = RUN[k](c)
        compare(name, actual, c["expect"])
print(f"{total} cases, {fails} failures")
sys.exit(1 if fails else 0)
