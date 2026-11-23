#!/usr/bin/env python3
"""Regenerate the macOS app and status-item assets from the source fish SVG."""

import json
from pathlib import Path
import subprocess
import tempfile
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[1]
ASSETS = ROOT / "App/Macker/Assets.xcassets"
SVG = "http://www.w3.org/2000/svg"
ET.register_namespace("", SVG)

# Solid menu-bar silhouette in the shared fish's coordinate space (viewBox 1 4 22 16).
# Tail stays a stroke fork; body is the stroked outline of the capsule (rx 7.1).
# Eye, idle gill, and running chevron are evenodd holes from the confirmed solid.
_TAIL = "M6.05 12 L2.2 7.05 M6.05 12 L2.2 16.95"
_BODY = "M12.25 4.9H15.35a7.1 7.1 0 0 1 0 14.2h-3.1a7.1 7.1 0 0 1 0-14.2Z"
_EYE = "M18.45 11a1.1 1.1 0 1 1-2.2 0a1.1 1.1 0 1 1 2.2 0Z"
_BLINK = "M16.25 10.4 H18.45 V11.6 H16.25 Z"
# The gill and chevron share their round end caps and vertical bounds (y=8..16).
_GILL = (
    "M11.534 8.379 Q14.104 12 11.534 15.621 "
    "A.9 .9 0 0 1 10.066 14.579 Q11.896 12 10.066 9.421 "
    "A.9 .9 0 0 1 11.534 8.379Z"
)
_STRIPE = (
    "M11.534 8.379 L13.734 11.479 A.9 .9 0 0 1 13.734 12.521 L11.534 15.621 "
    "A.9 .9 0 0 1 10.066 14.579 L11.896 12 L10.066 9.421 A.9 .9 0 0 1 11.534 8.379Z"
)


def element(tag, **attributes):
    return ET.Element(f"{{{SVG}}}{tag}", attributes)


def catalog(directory, contents):
    directory.mkdir(exist_ok=True)
    contents["info"] = {"author": "xcode", "version": 1}
    (directory / "Contents.json").write_text(json.dumps(contents, indent=2) + "\n")


def menu_fish_fill(running, blinking):
    parts = [_BODY, _BLINK if blinking else _EYE]
    parts.append(_STRIPE if running else _GILL)
    return " ".join(parts)


def write_menu_fish():
    assets = {"MenuFishIdle": (False, False), "MenuFishIdleBlink": (False, True),
              "MenuFishRunning": (True, False), "MenuFishRunningBlink": (True, True)}
    for name, (running, blinking) in assets.items():
        glyph = element("svg", viewBox="1 4 22 16", width="22", height="16")
        glyph.append(element("path", d=_TAIL, fill="none", stroke="#000000",
                             **{"stroke-width": "1.8", "stroke-linecap": "round"}))
        glyph.append(element("path", d=menu_fish_fill(running, blinking),
                             fill="#000000", **{"fill-rule": "evenodd"}))
        directory = ASSETS / f"{name}.imageset"
        catalog(directory, {"images": [{"idiom": "mac", "filename": "Fish.svg"}], "properties": {
            "preserves-vector-representation": True, "template-rendering-intent": "template",
        }})
        svg = ET.tostring(glyph, encoding="unicode")
        (directory / "Fish.svg").write_text("\n".join(line.rstrip() for line in svg.splitlines()) + "\n")


def write_app_icon():
    # Render only the transparent motif. Icon Composer owns the background,
    # shape, and appearance adaptations. A raster foreground preserves the
    # hollow outline across dark renditions.
    fish = ET.parse(ROOT / "App/Artwork/MackerFish.svg").getroot()
    layer = ASSETS.parent / "AppIcon.icon" / "Assets" / "Fish.png"
    layer.parent.mkdir(parents=True, exist_ok=True)
    silver = "#E4FAFD"
    fish.attrib.update({"viewBox": "-3.5 -3.5 31 31", "width": "1024", "height": "1024", "stroke": silver})
    fish[-1].set("fill", silver)
    with tempfile.TemporaryDirectory() as tmp:
        source = Path(tmp) / "Fish.svg"
        source.write_text(ET.tostring(fish, encoding="unicode"))
        subprocess.run(["/usr/bin/sips", "-s", "format", "png", str(source), "--out", str(layer)],
                       check=True, stdout=subprocess.DEVNULL)


def main():
    write_menu_fish()
    write_app_icon()


if __name__ == "__main__":
    main()
