# CI: checks Documents/selftest.json written by the app run with -selftest in the iPad simulator
import json, sys
r = json.load(open(sys.argv[1]))
checks = [
    ("web app loaded from the bundle", r.get("app") is True),
    ("native bridge on", r.get("native") is True),
    ("IndexedDB works (last work is kept)", r.get("idb") is True),
    ("library index served", isinstance(r.get("libindex"), int) and r["libindex"] > 1000),
    ("file opened through the app", r.get("doc") == "pcb"),
    ("Pencil double tap -> eraser on, again -> off", r.get("pencilTap") == "eraser:on" and r.get("pencilTap2") == "eraser:off"),
    ("three finger menu -> round chooser (layer, via, width, previous tool, range select, eraser)", r.get("menu") == "chooser:6"),
    ("chooser: front/back layer switch", r.get("chooseFlip") == "layer:B.Cu"),
    ("page zoom off (pinch is the drawing's)", "user-scalable=no" in str(r.get("viewport", "")) and r.get("pinchOff") is True and float(r.get("pageZoom", 9)) <= 1.01),
    ("slim layout on by default", r.get("slim") is True),
    ("Pencil Pro squeeze -> tool palette", str(r.get("palette", "")).startswith("palette:") and r.get("paletteShown") is True),
    ("Pencil Pro barrel roll -> selected part turns 90", r.get("roll") == "rotated:90"),
    ("saving goes to the native share sheet", "saved.kicad_pcb" in (r.get("saved") or [])),
]
bad = 0
for name, ok in checks:
    print(("PASS " if ok else "FAIL ") + name)
    bad += not ok
print(json.dumps(r, ensure_ascii=False, indent=1)[:3000])
sys.exit(1 if bad else 0)
