#!/usr/bin/env python3
"""Fetch and bundle the pinned official provider SVG logos for TokSpeed.

Uses only the Python standard library. Each upstream SVG is pinned by exact
commit URL and verified against its expected SHA-256 digest before conversion.

Conversions performed to match `ProviderLogo.parsePath` (no arcs, no shape
primitives, no CSS styles, no transforms, monochrome `fill="white"`):
  - Pure path artworks (gemini, pi, qwen, goose, roocode, kilocode):
    keep original path `d` coordinates verbatim, strip non-visual wrappers
    (`<g>`, `<defs>`, `<style>`, full-canvas `<clipPath>`), normalize fill to
    `white`.
  - Paths containing elliptical arcs `A/a` (lmstudio, copilot):
    parse using a strict W3C SVG Path Data state-machine parser (1-bit flag
    grammar, compact decimals, implicit repeated commands) and convert each
    elliptical arc to equivalent cubic Bezier segments `C` (sweep <= 90 deg)
    per W3C SVG 1.1 Appendix F.6.5/F.6.6, preserving winding direction.
  - Rounded `<rect>` elements (cline eyes):
    expand into closed cubic Bezier `<path>` elements using
    `kappa = 4 * (sqrt(2) - 1) / 3`.

Usage:
  python3 scripts/update-official-logos.py
  python3 scripts/update-official-logos.py --cache-dir /tmp/tokspeed-official-logos
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
import hashlib
import math
from pathlib import Path
import re
import sys
import urllib.request
import xml.etree.ElementTree as ET


SVG_NS = "http://www.w3.org/2000/svg"
KAPPA = 4.0 * (math.sqrt(2.0) - 1.0) / 3.0

# W3C SVG Path Data number production (matches compact decimals like `.5.5`, `-.1.2`, `1e-5`).
W3C_NUMBER_RE = re.compile(r"[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?")

# Exact regex used by Sources/TokSpeedApp/ProviderLogo.swift.
PROVIDER_LOGO_D_ATTR_RE = re.compile(r'\bd="([^"]+)"')
PROVIDER_LOGO_TOKEN_RE = re.compile(
    r"[MLHVCZSQTmlhvczsqt]|[-+]?(?:\d*\.)?\d+(?:[eE][-+]?\d+)?"
)

SKIP_CONTAINER_TAGS = frozenset({
    "defs",
    "clipPath",
    "mask",
    "symbol",
    "pattern",
    "title",
    "desc",
    "metadata",
    "style",
})


@dataclass(frozen=True)
class LogoSource:
    name: str
    url: str
    sha256: str
    license: str
    revision: str
    notes: str = ""


LOGO_SOURCES: tuple[LogoSource, ...] = (
    LogoSource(
        name="gemini",
        url="https://raw.githubusercontent.com/steipete/CodexBar/a26ca57b518667a659d69524c473af2735069612/Sources/CodexBar/Resources/ProviderIcon-gemini.svg",
        sha256="c67e54c663041fdebf0ce2f3ff9a8e76e1928cabaee74f7936450a01c1a40aa5",
        license="MIT",
        revision="a26ca57b518667a659d69524c473af2735069612",
        notes="Google 2025 Gemini four-point star via steipete/CodexBar",
    ),
    LogoSource(
        name="pi",
        url="https://raw.githubusercontent.com/steipete/CodexBar/a26ca57b518667a659d69524c473af2735069612/Sources/CodexBar/Resources/ProviderIcon-pi.svg",
        sha256="d527732fff4fa7a70df05a2c76edf2370d950047a0c3947fe9576d116ca73768",
        license="MIT",
        revision="a26ca57b518667a659d69524c473af2735069612",
        notes="Matches pi.dev/favicon.svg and badlogic/pi-mono pi-logo-on-dark.svg coordinate-for-coordinate",
    ),
    LogoSource(
        name="qwen",
        url="https://raw.githubusercontent.com/QwenLM/qwen-code/9e13a0aa13abbf45ccc7c821b2b20ac6f694851e/packages/vscode-ide-companion/assets/sidebar-icon.svg",
        sha256="e8411fe877bfbcc3bb70739fa6130180ec77ed6fe58430297a4e751cf687bbe0",
        license="Apache-2.0",
        revision="9e13a0aa13abbf45ccc7c821b2b20ac6f694851e",
        notes="Qwen Code 2026 official monochrome sidebar icon",
    ),
    LogoSource(
        name="lmstudio",
        url="https://raw.githubusercontent.com/simple-icons/simple-icons/9a08d3fb5d045bbc204d01c17c866d2c64377610/icons/lmstudio.svg",
        sha256="16e14708a6ecd687e33700b6e9d47e2e60800407d7f995610871603ddbe3816c",
        license="CC0-1.0",
        revision="9a08d3fb5d045bbc204d01c17c866d2c64377610",
        notes="Byte-identical to https://files.lmstudio.ai/lmstudio_icon2.svg (submitted by LM Studio team)",
    ),
    LogoSource(
        name="copilot",
        url="https://raw.githubusercontent.com/primer/octicons/3373ca66d742139a82ba6cac8e25bde287b79c15/icons/copilot-24.svg",
        sha256="eeafb3c2f333e04ccf7d031ae215f7adafaed4c6352556b0bf79496e048bcdd7",
        license="MIT",
        revision="3373ca66d742139a82ba6cac8e25bde287b79c15",
        notes="GitHub Primer Octicons copilot-24.svg",
    ),
    LogoSource(
        name="goose",
        url="https://raw.githubusercontent.com/block/goose/52b3d71647a196cfc6148759ae94505f42720f76/documentation/static/img/goose.svg",
        sha256="27cb1fef4a85a1779394dbfd0c7d5285d8cb6b120b36446b1cdbd9aad798da0b",
        license="Apache-2.0",
        revision="52b3d71647a196cfc6148759ae94505f42720f76",
        notes="Block Goose official icon",
    ),
    LogoSource(
        name="cline",
        url="https://raw.githubusercontent.com/cline/cline/fa6a3452b84b64cf6b04c59aebdb42f1386c540a/apps/vscode/assets/icons/icon.svg",
        sha256="6aab009bf089a8dc1b5452c05c471244a08595b78fd639835eacc0821b887c06",
        license="Apache-2.0",
        revision="fa6a3452b84b64cf6b04c59aebdb42f1386c540a",
        notes="Cline VS Code extension official icon",
    ),
    LogoSource(
        name="roocode",
        url="https://raw.githubusercontent.com/RooCodeInc/Roo-Code/b867ec9145750d0ae1ff7f02d35406e9bf2a0b16/src/assets/icons/icon.svg",
        sha256="000ec2162a72986334d517641efa3502735f6b53b9293d9772db92be679c8032",
        license="Apache-2.0",
        revision="b867ec9145750d0ae1ff7f02d35406e9bf2a0b16",
        notes="Roo Code VS Code Activity Bar official kangaroo icon",
    ),
    LogoSource(
        name="kilocode",
        url="https://raw.githubusercontent.com/Kilo-Org/kilocode/a044facb09a0fc4038c77d8d2a8b05ee0b38b8a7/packages/kilo-docs/public/img/logo.svg",
        sha256="3cd579fe1be8b91dd7d3dbdaa63e4079623c81e39766de3b18bef1b8478c65c2",
        license="MIT",
        revision="a044facb09a0fc4038c77d8d2a8b05ee0b38b8a7",
        notes="Kilo Code official mark (matches Kilo-Org/kilo-design KiloMark.tsx)",
    ),
)


def fmt_num(value: float, decimals: int = 6) -> str:
    """Format a finite float cleanly with up to `decimals` decimal places."""
    if not math.isfinite(value):
        raise ValueError(f"Non-finite coordinate: {value!r}")
    rounded = round(value, decimals)
    if rounded == 0.0:
        return "0"
    text = f"{rounded:.{decimals}f}".rstrip("0").rstrip(".")
    return "0" if text in ("", "-0") else text


def local_name(tag: str) -> str:
    if "}" in tag:
        return tag.split("}", 1)[1]
    return tag


def arc_to_cubics(
    x1: float,
    y1: float,
    rx: float,
    ry: float,
    x_axis_rotation_deg: float,
    large_arc_flag: int,
    sweep_flag: int,
    x2: float,
    y2: float,
) -> list[tuple[tuple[float, float], tuple[float, float], tuple[float, float]]]:
    """Convert an SVG elliptical arc to cubic Bezier segments per W3C SVG 1.1 F.6.5/F.6.6.

    Each returned item is `(c1, c2, end)` in absolute coordinates, with each
    segment spanning at most 90 degrees (`pi / 2`).
    """
    if x1 == x2 and y1 == y2:
        return []
    rx = abs(rx)
    ry = abs(ry)
    if rx == 0.0 or ry == 0.0:
        # Degenerate arc -> straight line represented by degenerate cubic (caller may emit L).
        return [((x1, y1), (x2, y2), (x2, y2))]

    phi = math.radians(x_axis_rotation_deg % 360.0)
    cos_phi = math.cos(phi)
    sin_phi = math.sin(phi)

    # Step 1 (F.6.5.1): Compute (x1', y1')
    dx = (x1 - x2) * 0.5
    dy = (y1 - y2) * 0.5
    x1p = cos_phi * dx + sin_phi * dy
    y1p = -sin_phi * dx + cos_phi * dy

    # Step 1.5 (F.6.6.2 & F.6.6.3): Scale up radii if too small
    rx_sq = rx * rx
    ry_sq = ry * ry
    x1p_sq = x1p * x1p
    y1p_sq = y1p * y1p
    lam = x1p_sq / rx_sq + y1p_sq / ry_sq
    if lam > 1.0:
        scale = math.sqrt(lam)
        rx *= scale
        ry *= scale
        rx_sq = rx * rx
        ry_sq = ry * ry

    # Step 2 (F.6.5.2): Compute (cx', cy')
    num = rx_sq * ry_sq - rx_sq * y1p_sq - ry_sq * x1p_sq
    den = rx_sq * y1p_sq + ry_sq * x1p_sq
    coef = math.sqrt(max(0.0, num / den)) if den > 0.0 else 0.0
    if large_arc_flag == sweep_flag:
        coef = -coef
    cxp = coef * (rx * y1p / ry)
    cyp = coef * (-ry * x1p / rx)

    # Step 3 (F.6.5.3): Compute center (cx, cy)
    cx = cos_phi * cxp - sin_phi * cyp + (x1 + x2) * 0.5
    cy = sin_phi * cxp + cos_phi * cyp + (y1 + y2) * 0.5

    # Step 4 (F.6.5.4-6): Compute start angle theta1 and sweep dtheta
    ux = (x1p - cxp) / rx
    uy = (y1p - cyp) / ry
    vx = (-x1p - cxp) / rx
    vy = (-y1p - cyp) / ry

    theta1 = math.atan2(uy, ux)
    dtheta = math.atan2(ux * vy - uy * vx, ux * vx + uy * vy)
    if sweep_flag == 0 and dtheta > 0.0:
        dtheta -= 2.0 * math.pi
    elif sweep_flag == 1 and dtheta < 0.0:
        dtheta += 2.0 * math.pi

    # Split into segments of at most 90 degrees (pi / 2)
    segments = max(1, math.ceil(abs(dtheta) / (math.pi * 0.5)))
    delta = dtheta / segments
    alpha = (4.0 / 3.0) * math.tan(delta * 0.25)

    def map_unit(u: float, v: float) -> tuple[float, float]:
        ex = rx * u
        ey = ry * v
        return (
            cx + cos_phi * ex - sin_phi * ey,
            cy + sin_phi * ex + cos_phi * ey,
        )

    cubics: list[tuple[tuple[float, float], tuple[float, float], tuple[float, float]]] = []
    for i in range(segments):
        eta1 = theta1 + i * delta
        eta2 = eta1 + delta
        cos1, sin1 = math.cos(eta1), math.sin(eta1)
        cos2, sin2 = math.cos(eta2), math.sin(eta2)

        q1 = map_unit(cos1 - alpha * sin1, sin1 + alpha * cos1)
        q2 = map_unit(cos2 + alpha * sin2, sin2 - alpha * cos2)
        end = (x2, y2) if i == segments - 1 else map_unit(cos2, sin2)
        cubics.append((q1, q2, end))

    return cubics


class W3CSvgPathScanner:
    """Strict state-machine scanner adhering to the W3C SVG Path Data grammar."""

    VALID_COMMANDS = frozenset("MLHVCZSQTAmlhvczsqta")

    def __init__(self, d: str) -> None:
        self.d = d
        self.n = len(d)
        self.pos = 0

    def skip_wsp(self) -> None:
        while self.pos < self.n and self.d[self.pos] in " \t\r\n\f":
            self.pos += 1

    def skip_comma_wsp(self) -> None:
        self.skip_wsp()
        if self.pos < self.n and self.d[self.pos] == ",":
            self.pos += 1
            self.skip_wsp()

    def eof(self) -> bool:
        self.skip_wsp()
        return self.pos >= self.n

    def peek_is_command(self) -> bool:
        self.skip_wsp()
        return self.pos < self.n and self.d[self.pos].isalpha()

    def has_more_args(self) -> bool:
        saved = self.pos
        self.skip_comma_wsp()
        if self.pos >= self.n:
            self.pos = saved
            return False
        ch = self.d[self.pos]
        self.pos = saved
        return ch in "0123456789.+-"

    def read_command(self) -> str:
        self.skip_wsp()
        if self.pos >= self.n:
            raise ValueError("Unexpected end of SVG path data")
        ch = self.d[self.pos]
        if ch not in self.VALID_COMMANDS:
            raise ValueError(f"Unsupported SVG path command {ch!r} at offset {self.pos}")
        self.pos += 1
        return ch

    def read_number_raw(self) -> tuple[float, str]:
        self.skip_comma_wsp()
        m = W3C_NUMBER_RE.match(self.d, self.pos)
        if not m:
            snippet = self.d[self.pos:self.pos + 24]
            raise ValueError(f"Expected number at offset {self.pos}: {snippet!r}")
        raw = m.group(0)
        self.pos = m.end()
        val = float(raw)
        if not math.isfinite(val):
            raise ValueError(f"Non-finite number {raw!r} at offset {self.pos}")
        return val, raw

    def read_flag(self) -> int:
        self.skip_comma_wsp()
        if self.pos >= self.n or self.d[self.pos] not in ("0", "1"):
            snippet = self.d[self.pos:self.pos + 24]
            raise ValueError(f"Expected 1-bit arc flag ('0'|'1') at offset {self.pos}: {snippet!r}")
        flag = int(self.d[self.pos])
        self.pos += 1
        return flag


def convert_path_arcs_to_cubics(d: str) -> str:
    """Replace all elliptical arc commands `A/a` with equivalent cubic `C` commands.

    Non-arc commands preserve their original coordinates verbatim. If a smooth
    cubic `S/s` immediately follows an `A/a`, it is expanded into an explicit
    `C` whose first control point equals the current point so cubic reflection
    semantics are strictly preserved.
    """
    scanner = W3CSvgPathScanner(d)
    out: list[str] = []

    cur_x = 0.0
    cur_y = 0.0
    start_x = 0.0
    start_y = 0.0
    prev_orig_cmd = ""
    is_first_segment = True

    while not scanner.eof():
        cmd = scanner.read_command()
        active = cmd

        if active in ("Z", "z"):
            out.append(active)
            cur_x, cur_y = start_x, start_y
            prev_orig_cmd = active
            is_first_segment = False
            continue

        # Each command consumes at least one argument group, then repeats while args remain.
        first_tuple = True
        while first_tuple or scanner.has_more_args():
            first_tuple = False
            rel = active.islower()
            upper = active.upper()

            if upper == "M":
                x, rx_s = scanner.read_number_raw()
                y, ry_s = scanner.read_number_raw()
                if rel and not is_first_segment:
                    nx, ny = cur_x + x, cur_y + y
                else:
                    nx, ny = x, y
                out.append(f"{active}{rx_s} {ry_s}")
                cur_x, cur_y = nx, ny
                start_x, start_y = nx, ny
                prev_orig_cmd = active
                is_first_segment = False
                active = "l" if rel else "L"

            elif upper == "L":
                x, rx_s = scanner.read_number_raw()
                y, ry_s = scanner.read_number_raw()
                nx, ny = (cur_x + x, cur_y + y) if rel else (x, y)
                out.append(f"{active}{rx_s} {ry_s}")
                cur_x, cur_y = nx, ny
                prev_orig_cmd = active
                is_first_segment = False

            elif upper == "H":
                x, rx_s = scanner.read_number_raw()
                nx = cur_x + x if rel else x
                out.append(f"{active}{rx_s}")
                cur_x = nx
                prev_orig_cmd = active
                is_first_segment = False

            elif upper == "V":
                y, ry_s = scanner.read_number_raw()
                ny = cur_y + y if rel else y
                out.append(f"{active}{ry_s}")
                cur_y = ny
                prev_orig_cmd = active
                is_first_segment = False

            elif upper == "C":
                c1x, c1x_s = scanner.read_number_raw()
                c1y, c1y_s = scanner.read_number_raw()
                c2x, c2x_s = scanner.read_number_raw()
                c2y, c2y_s = scanner.read_number_raw()
                ex, ex_s = scanner.read_number_raw()
                ey, ey_s = scanner.read_number_raw()
                nx, ny = (cur_x + ex, cur_y + ey) if rel else (ex, ey)
                out.append(f"{active}{c1x_s} {c1y_s} {c2x_s} {c2y_s} {ex_s} {ey_s}")
                cur_x, cur_y = nx, ny
                prev_orig_cmd = active
                is_first_segment = False

            elif upper == "S":
                c2x, c2x_s = scanner.read_number_raw()
                c2y, c2y_s = scanner.read_number_raw()
                ex, ex_s = scanner.read_number_raw()
                ey, ey_s = scanner.read_number_raw()
                abs_c2x, abs_c2y = (cur_x + c2x, cur_y + c2y) if rel else (c2x, c2y)
                nx, ny = (cur_x + ex, cur_y + ey) if rel else (ex, ey)
                if prev_orig_cmd in ("A", "a"):
                    # Preserve non-reflected first control point after an arc that became `C`.
                    out.append(
                        f"C{fmt_num(cur_x)} {fmt_num(cur_y)} "
                        f"{fmt_num(abs_c2x)} {fmt_num(abs_c2y)} "
                        f"{fmt_num(nx)} {fmt_num(ny)}"
                    )
                else:
                    out.append(f"{active}{c2x_s} {c2y_s} {ex_s} {ey_s}")
                cur_x, cur_y = nx, ny
                prev_orig_cmd = active
                is_first_segment = False

            elif upper == "Q":
                qx, qx_s = scanner.read_number_raw()
                qy, qy_s = scanner.read_number_raw()
                ex, ex_s = scanner.read_number_raw()
                ey, ey_s = scanner.read_number_raw()
                nx, ny = (cur_x + ex, cur_y + ey) if rel else (ex, ey)
                out.append(f"{active}{qx_s} {qy_s} {ex_s} {ey_s}")
                cur_x, cur_y = nx, ny
                prev_orig_cmd = active
                is_first_segment = False

            elif upper == "T":
                ex, ex_s = scanner.read_number_raw()
                ey, ey_s = scanner.read_number_raw()
                nx, ny = (cur_x + ex, cur_y + ey) if rel else (ex, ey)
                out.append(f"{active}{ex_s} {ey_s}")
                cur_x, cur_y = nx, ny
                prev_orig_cmd = active
                is_first_segment = False

            elif upper == "A":
                rx, _ = scanner.read_number_raw()
                ry, _ = scanner.read_number_raw()
                rot, _ = scanner.read_number_raw()
                large_arc = scanner.read_flag()
                sweep = scanner.read_flag()
                ex, _ = scanner.read_number_raw()
                ey, _ = scanner.read_number_raw()
                nx, ny = (cur_x + ex, cur_y + ey) if rel else (ex, ey)

                if cur_x == nx and cur_y == ny:
                    pass
                elif rx == 0.0 or ry == 0.0:
                    out.append(f"L{fmt_num(nx)} {fmt_num(ny)}")
                else:
                    cubics = arc_to_cubics(
                        cur_x, cur_y, rx, ry, rot, large_arc, sweep, nx, ny
                    )
                    for c1, c2, end in cubics:
                        out.append(
                            f"C{fmt_num(c1[0])} {fmt_num(c1[1])} "
                            f"{fmt_num(c2[0])} {fmt_num(c2[1])} "
                            f"{fmt_num(end[0])} {fmt_num(end[1])}"
                        )
                cur_x, cur_y = nx, ny
                prev_orig_cmd = active
                is_first_segment = False

            else:
                raise ValueError(f"Unexpected SVG path command: {active!r}")

    return "".join(out)


def rect_to_path_d(elem: ET.Element) -> str:
    """Convert an SVG `<rect>` (including `rx`/`ry` rounded corners) into a closed path."""
    x = float(elem.get("x", "0"))
    y = float(elem.get("y", "0"))
    w = float(elem.get("width", "0"))
    h = float(elem.get("height", "0"))
    if w <= 0.0 or h <= 0.0:
        raise ValueError(f"Non-positive <rect> dimensions: width={w}, height={h}")

    rx_attr = elem.get("rx")
    ry_attr = elem.get("ry")
    if rx_attr is None and ry_attr is None:
        rx = ry = 0.0
    elif rx_attr is not None and ry_attr is None:
        rx = ry = float(rx_attr)
    elif rx_attr is None and ry_attr is not None:
        rx = ry = float(ry_attr)
    else:
        rx = float(rx_attr)
        ry = float(ry_attr)

    rx = min(max(rx, 0.0), w * 0.5)
    ry = min(max(ry, 0.0), h * 0.5)

    if rx == 0.0 or ry == 0.0:
        return f"M{fmt_num(x)} {fmt_num(y)}H{fmt_num(x + w)}V{fmt_num(y + h)}H{fmt_num(x)}Z"

    kx = KAPPA * rx
    ky = KAPPA * ry
    x0, x1 = x, x + w
    y0, y1 = y, y + h

    parts = [f"M{fmt_num(x0 + rx)} {fmt_num(y0)}"]
    if w > 2.0 * rx + 1e-12:
        parts.append(f"H{fmt_num(x1 - rx)}")
    # Top-right corner
    parts.append(
        f"C{fmt_num(x1 - rx + kx)} {fmt_num(y0)} "
        f"{fmt_num(x1)} {fmt_num(y0 + ry - ky)} "
        f"{fmt_num(x1)} {fmt_num(y0 + ry)}"
    )
    if h > 2.0 * ry + 1e-12:
        parts.append(f"V{fmt_num(y1 - ry)}")
    # Bottom-right corner
    parts.append(
        f"C{fmt_num(x1)} {fmt_num(y1 - ry + ky)} "
        f"{fmt_num(x1 - rx + kx)} {fmt_num(y1)} "
        f"{fmt_num(x1 - rx)} {fmt_num(y1)}"
    )
    if w > 2.0 * rx + 1e-12:
        parts.append(f"H{fmt_num(x0 + rx)}")
    # Bottom-left corner
    parts.append(
        f"C{fmt_num(x0 + rx - kx)} {fmt_num(y1)} "
        f"{fmt_num(x0)} {fmt_num(y1 - ry + ky)} "
        f"{fmt_num(x0)} {fmt_num(y1 - ry)}"
    )
    if h > 2.0 * ry + 1e-12:
        parts.append(f"V{fmt_num(y0 + ry)}")
    # Top-left corner
    parts.append(
        f"C{fmt_num(x0)} {fmt_num(y0 + ry - ky)} "
        f"{fmt_num(x0 + rx - kx)} {fmt_num(y0)} "
        f"{fmt_num(x0 + rx)} {fmt_num(y0)}"
    )
    parts.append("Z")
    return "".join(parts)


def verify_full_canvas_clip_path(
    root: ET.Element,
    clip_ref: str,
    viewbox: tuple[float, float, float, float],
) -> None:
    """Allow stripping a `<clipPath>` only when it is an exact full-canvas rect."""
    m = re.fullmatch(r"url\(#([^)]+)\)", clip_ref.strip())
    if not m:
        raise ValueError(f"Unsupported clip-path reference: {clip_ref!r}")
    clip_id = m.group(1)
    clip_el = None
    for el in root.iter():
        if local_name(el.tag) == "clipPath" and el.get("id") == clip_id:
            clip_el = el
            break
    if clip_el is None:
        raise ValueError(f"Referenced clipPath #{clip_id} not found")
    children = list(clip_el)
    if len(children) != 1 or local_name(children[0].tag) != "rect":
        raise ValueError(f"Non-trivial clipPath #{clip_id} cannot be safely stripped")
    rect = children[0]
    rx = float(rect.get("x", "0"))
    ry = float(rect.get("y", "0"))
    rw = float(rect.get("width", "0"))
    rh = float(rect.get("height", "0"))
    vx, vy, vw, vh = viewbox
    if rx > vx + 1e-6 or ry > vy + 1e-6 or rx + rw < vx + vw - 1e-6 or ry + rh < vy + vh - 1e-6:
        raise ValueError(
            f"clipPath #{clip_id} ({rx}, {ry}, {rw}, {rh}) clips smaller than viewBox {viewbox}"
        )


def normalize_svg(raw_bytes: bytes, source_name: str) -> str:
    """Convert an upstream official SVG into TokSpeed's ProviderLogo subset."""
    root = ET.fromstring(raw_bytes)
    if local_name(root.tag) != "svg":
        raise ValueError(f"{source_name}: root element is not <svg>")

    viewbox_str = (root.get("viewBox") or "").strip()
    vb_parts = [float(p) for p in re.split(r"[\s,]+", viewbox_str) if p]
    if len(vb_parts) != 4 or vb_parts[2] <= 0 or vb_parts[3] <= 0:
        raise ValueError(f"{source_name}: invalid viewBox {viewbox_str!r}")
    viewbox = (vb_parts[0], vb_parts[1], vb_parts[2], vb_parts[3])

    extracted_paths: list[tuple[str, str | None]] = []

    def walk(elem: ET.Element) -> None:
        for child in elem:
            tag = local_name(child.tag)
            if tag in SKIP_CONTAINER_TAGS:
                continue

            if child.get("transform"):
                raise ValueError(f"{source_name}: unsupported transform on <{tag}>: {child.get('transform')!r}")
            stroke = (child.get("stroke") or "").strip().lower()
            if stroke and stroke != "none":
                raise ValueError(f"{source_name}: unsupported stroke on <{tag}>: {stroke!r}")
            clip_path = child.get("clip-path")
            if clip_path:
                verify_full_canvas_clip_path(root, clip_path, viewbox)

            if tag == "g":
                walk(child)
            elif tag == "path":
                d_raw = (child.get("d") or "").strip()
                if not d_raw:
                    raise ValueError(f"{source_name}: empty <path> element")
                if "A" in d_raw or "a" in d_raw:
                    d_out = convert_path_arcs_to_cubics(d_raw)
                else:
                    # Keep original path coordinates verbatim when no arcs exist.
                    d_out = d_raw
                fill_rule = child.get("fill-rule")
                extracted_paths.append((d_out, fill_rule))
            elif tag == "rect":
                d_out = rect_to_path_d(child)
                extracted_paths.append((d_out, None))
            else:
                raise ValueError(f"{source_name}: unsupported drawable SVG element <{tag}>")

    walk(root)
    if not extracted_paths:
        raise ValueError(f"{source_name}: no drawable paths extracted")

    path_tags: list[str] = []
    for d_out, fill_rule in extracted_paths:
        if fill_rule == "evenodd":
            path_tags.append(f'<path fill="white" fill-rule="evenodd" d="{d_out}"/>')
        else:
            path_tags.append(f'<path fill="white" d="{d_out}"/>')

    result = (
        f'<svg xmlns="{SVG_NS}" viewBox="{viewbox_str}">'
        + "".join(path_tags)
        + "</svg>\n"
    )
    assert_provider_logo_compatible(result, source_name)
    return result


def assert_provider_logo_compatible(svg: str, name: str) -> None:
    """Mirror `ProviderLogo.parsePath` strictly to catch any incompatibility early."""
    forbidden = (
        "<rect",
        "<circle",
        "<ellipse",
        "<polygon",
        "<polyline",
        "<line",
        "<style",
        "<defs",
        "transform",
        "stroke",
    )
    lowered = svg.lower()
    for token in forbidden:
        if token in lowered:
            raise AssertionError(f"{name}.svg contains forbidden construct {token!r}")

    if 'fill="white"' not in svg:
        raise AssertionError(f'{name}.svg missing fill="white"')

    matches = PROVIDER_LOGO_D_ATTR_RE.findall(svg)
    if not matches:
        raise AssertionError(f"{name}.svg has no d=\"...\" path attributes")

    min_x = float("inf")
    min_y = float("inf")
    max_x = float("-inf")
    max_y = float("-inf")

    def touch(px: float, py: float) -> None:
        nonlocal min_x, min_y, max_x, max_y
        min_x = min(min_x, px)
        min_y = min(min_y, py)
        max_x = max(max_x, px)
        max_y = max(max_y, py)

    for d in matches:
        if "A" in d or "a" in d:
            raise AssertionError(f"{name}.svg still contains arc command A/a")
        residue = PROVIDER_LOGO_TOKEN_RE.sub("", d)
        if residue.strip(" \t\r\n,"):
            raise AssertionError(f"{name}.svg has unrecognized tokens: {residue!r}")
        tokens = PROVIDER_LOGO_TOKEN_RE.findall(d)

        # Simulate ProviderLogo.appendSubpath exactly
        idx = 0
        cur_x = cur_y = 0.0
        start_x = start_y = 0.0

        def is_cmd(tok: str) -> bool:
            return len(tok) == 1 and tok.isalpha()

        def has_more_numbers() -> bool:
            return idx < len(tokens) and not is_cmd(tokens[idx])

        def next_num() -> float:
            nonlocal idx
            if idx >= len(tokens) or is_cmd(tokens[idx]):
                raise AssertionError(f"{name}.svg missing expected numeric operand at token {idx}")
            val = float(tokens[idx])
            if not math.isfinite(val):
                raise AssertionError(f"{name}.svg non-finite number {tokens[idx]!r}")
            idx += 1
            return val

        def next_pt(rel: bool) -> tuple[float, float]:
            x = next_num()
            y = next_num()
            return (cur_x + x, cur_y + y) if rel else (x, y)

        while idx < len(tokens):
            if not is_cmd(tokens[idx]):
                raise AssertionError(f"{name}.svg expected command at token {idx}: {tokens[idx]!r}")
            active = tokens[idx]
            idx += 1
            if active in ("Z", "z"):
                cur_x, cur_y = start_x, start_y
                continue
            while True:
                rel = active.islower()
                up = active.upper()
                if up == "M":
                    cur_x, cur_y = next_pt(rel)
                    start_x, start_y = cur_x, cur_y
                    touch(cur_x, cur_y)
                    active = "l" if rel else "L"
                elif up == "L":
                    cur_x, cur_y = next_pt(rel)
                    touch(cur_x, cur_y)
                elif up == "H":
                    x = next_num()
                    cur_x = cur_x + x if rel else x
                    touch(cur_x, cur_y)
                elif up == "V":
                    y = next_num()
                    cur_y = cur_y + y if rel else y
                    touch(cur_x, cur_y)
                elif up == "C":
                    c1 = next_pt(rel)
                    c2 = next_pt(rel)
                    end = next_pt(rel)
                    touch(*c1)
                    touch(*c2)
                    touch(*end)
                    cur_x, cur_y = end
                elif up == "S":
                    c2 = next_pt(rel)
                    end = next_pt(rel)
                    touch(*c2)
                    touch(*end)
                    cur_x, cur_y = end
                elif up == "Q":
                    q = next_pt(rel)
                    end = next_pt(rel)
                    touch(*q)
                    touch(*end)
                    cur_x, cur_y = end
                elif up == "T":
                    end = next_pt(rel)
                    touch(*end)
                    cur_x, cur_y = end
                else:
                    raise AssertionError(f"{name}.svg unsupported command {active!r}")
                if not has_more_numbers():
                    break

    if not (max_x > min_x and max_y > min_y):
        raise AssertionError(f"{name}.svg produced empty bounding box")


def load_source_bytes(src: LogoSource, cache_dir: Path | None) -> tuple[bytes, str]:
    """Load source SVG bytes from local cache or pinned URL, verifying SHA-256."""
    if cache_dir is not None:
        direct = cache_dir / f"{src.name}.svg"
        if direct.is_file():
            data = direct.read_bytes()
            actual = hashlib.sha256(data).hexdigest()
            if actual != src.sha256:
                raise ValueError(
                    f"{src.name}: cache file {direct} SHA-256 mismatch: "
                    f"expected {src.sha256}, got {actual}"
                )
            return data, str(direct)

        # Search cache directory recursively for a byte-verified original matching SHA-256.
        for candidate in sorted(cache_dir.rglob("*.svg")):
            if not candidate.is_file():
                continue
            data = candidate.read_bytes()
            if hashlib.sha256(data).hexdigest() == src.sha256:
                return data, str(candidate)

        raise FileNotFoundError(
            f"{src.name}: no cached SVG matching SHA-256 {src.sha256} under {cache_dir}"
        )

    req = urllib.request.Request(
        src.url,
        headers={"User-Agent": "TokSpeed-Logo-Updater/1.0"},
    )
    with urllib.request.urlopen(req, timeout=30) as resp:
        data = resp.read()
    actual = hashlib.sha256(data).hexdigest()
    if actual != src.sha256:
        raise ValueError(
            f"{src.name}: upstream {src.url} SHA-256 mismatch: "
            f"expected {src.sha256}, got {actual}"
        )
    return data, src.url


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Fetch/verify pinned official provider SVG logos and bundle them for TokSpeed."
    )
    parser.add_argument(
        "--cache-dir",
        type=Path,
        default=None,
        help="Read verified upstream originals from a local cache directory instead of fetching online.",
    )
    parser.add_argument(
        "--only",
        nargs="+",
        choices=[s.name for s in LOGO_SOURCES],
        default=None,
        help="Update only the specified logo(s).",
    )
    args = parser.parse_args(argv)

    repo_root = Path(__file__).resolve().parent.parent
    out_dir = repo_root / "Resources" / "Logos"
    out_dir.mkdir(parents=True, exist_ok=True)

    selected = [s for s in LOGO_SOURCES if args.only is None or s.name in args.only]
    for src in selected:
        raw, origin = load_source_bytes(src, args.cache_dir)
        bundled = normalize_svg(raw, src.name)
        out_path = out_dir / f"{src.name}.svg"
        out_path.write_text(bundled, encoding="utf-8")
        path_count = len(PROVIDER_LOGO_D_ATTR_RE.findall(bundled))
        print(
            f"[OK] {src.name:10s} paths={path_count} bytes={len(bundled.encode('utf-8')):5d} "
            f"sha256={src.sha256[:12]}... <- {origin}"
        )

    return 0


if __name__ == "__main__":
    sys.exit(main())
