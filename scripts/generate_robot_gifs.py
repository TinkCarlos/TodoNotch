#!/usr/bin/env python3
"""Generate crisp 4x supersampled animated GIFs for TodoNotch's 8 robot moods."""

from __future__ import annotations

import argparse
import math
from pathlib import Path
from typing import Callable, List, Tuple

from PIL import Image, ImageDraw, ImageFilter

# Canvas drawn at 224x156 (2x supersample of 112x78, which is 4x of 28x19.5 header)
DRAW_W, DRAW_H = 224, 156
OUT_W, OUT_H = 112, 78

MOODS: List[Tuple[str, int]] = [
    ("idle", 0xC7E6F9),
    ("lightWorkload", 0x93C5FD),
    ("heavyWorkload", 0xA5B4FC),
    ("running", 0x38BDF8),
    ("success", 0x4ADE80),
    ("attention", 0xFBBF24),
    ("error", 0xFF6668),
    ("missed", 0xFB7185),
]

TEAR_BLUE = (122, 184, 224)
BLUSH_PINK = (255, 122, 158)
STAR_GOLD = (253, 224, 71)
BASE_BG = (9, 11, 15)


def hex_to_rgb(hex_val: int) -> Tuple[int, int, int]:
    return ((hex_val >> 16) & 0xFF, (hex_val >> 8) & 0xFF, hex_val & 0xFF)


def blend(c1: Tuple[int, int, int], c2: Tuple[int, int, int], t: float) -> Tuple[int, int, int]:
    return (
        int(round(c1[0] + (c2[0] - c1[0]) * t)),
        int(round(c1[1] + (c2[1] - c1[1]) * t)),
        int(round(c1[2] + (c2[2] - c1[2]) * t)),
    )


def lerp(a: float, b: float, t: float) -> float:
    return a + (b - a) * t


def smoothstep(t: float) -> float:
    t = max(0.0, min(1.0, t))
    return t * t * (3.0 - 2.0 * t)


def blink_factor(frame_idx: int, center: int) -> float:
    """5-frame natural eyelid close/open curve: 1.0 -> 0.55 -> 0.14 -> 0.55 -> 1.0."""
    d = abs(frame_idx - center)
    if d == 0:
        return 0.14
    if d == 1:
        return 0.55
    return 1.0


def make_background(accent: Tuple[int, int, int], pulse: float = 0.0) -> Image.Image:
    tint = max(0.08, min(0.24, 0.11 + pulse))
    bg_rgb = blend(BASE_BG, accent, tint)
    img = Image.new("RGBA", (DRAW_W, DRAW_H), bg_rgb + (255,))
    vig = Image.new("RGBA", (DRAW_W, DRAW_H), (0, 0, 0, 0))
    vd = ImageDraw.Draw(vig)
    vd.rounded_rectangle(
        [10, 10, DRAW_W - 10, DRAW_H - 10],
        radius=30,
        outline=(0, 0, 0, 48),
        width=14,
    )
    vig = vig.filter(ImageFilter.GaussianBlur(radius=6))
    return Image.alpha_composite(img, vig)


def draw_round_arc(
    draw: ImageDraw.ImageDraw,
    cx: float,
    cy: float,
    rx: float,
    ry: float,
    upward: bool,
    color: Tuple[int, int, int, int],
    width: int,
    steps: int = 24,
) -> None:
    pts = []
    for i in range(steps + 1):
        theta = math.pi * (i / steps)
        x = cx - rx * math.cos(theta)
        y = cy - ry * math.sin(theta) if upward else cy + ry * math.sin(theta)
        pts.append((x, y))
    draw.line(pts, fill=color, width=width, joint="curve")
    r = width / 2.0
    for px, py in (pts[0], pts[-1]):
        draw.ellipse([px - r, py - r, px + r, py + r], fill=color)


def draw_capsule(
    draw: ImageDraw.ImageDraw,
    cx: float,
    cy: float,
    w: float,
    h: float,
    color: Tuple[int, int, int, int],
    angle_deg: float = 0.0,
) -> None:
    if abs(angle_deg) < 0.1:
        r = min(w, h) / 2.0
        draw.rounded_rectangle([cx - w / 2, cy - h / 2, cx + w / 2, cy + h / 2], radius=r, fill=color)
        return
    rad = math.radians(angle_deg)
    ca, sa = math.cos(rad), math.sin(rad)
    half_len = max(0.0, (w - h) / 2.0)
    r = h / 2.0
    p1 = (cx - half_len * ca, cy - half_len * sa)
    p2 = (cx + half_len * ca, cy + half_len * sa)
    draw.line([p1, p2], fill=color, width=int(round(h)))
    for px, py in (p1, p2):
        draw.ellipse([px - r, py - r, px + r, py + r], fill=color)


def draw_star(
    draw: ImageDraw.ImageDraw,
    cx: float,
    cy: float,
    radius: float,
    color: Tuple[int, int, int, int],
    inner_ratio: float = 0.30,
) -> None:
    if radius < 1.5:
        return
    inner = radius * inner_ratio
    pts = [
        (cx, cy - radius),
        (cx + inner, cy - inner),
        (cx + radius, cy),
        (cx + inner, cy + inner),
        (cx, cy + radius),
        (cx - inner, cy + inner),
        (cx - radius, cy),
        (cx - inner, cy - inner),
    ]
    draw.polygon(pts, fill=color)


def draw_droplet(
    draw: ImageDraw.ImageDraw,
    cx: float,
    cy: float,
    w: float,
    h: float,
    color: Tuple[int, int, int, int],
) -> None:
    top = (cx, cy - h * 0.5)
    left_c = (cx - w * 0.52, cy + h * 0.12)
    right_c = (cx + w * 0.52, cy + h * 0.12)
    r = w * 0.48
    draw.polygon([top, left_c, right_c], fill=color)
    draw.ellipse([cx - r, cy + h * 0.5 - 2 * r, cx + r, cy + h * 0.5], fill=color)


def draw_cat_mouth(
    draw: ImageDraw.ImageDraw,
    cx: float,
    cy: float,
    w: float,
    h: float,
    color: Tuple[int, int, int, int],
    width: int,
) -> None:
    draw_round_arc(draw, cx - w * 0.25, cy - h * 0.15, w * 0.25, h * 0.85, False, color, width, 14)
    draw_round_arc(draw, cx + w * 0.25, cy - h * 0.15, w * 0.25, h * 0.85, False, color, width, 14)


def draw_cross_eye(
    draw: ImageDraw.ImageDraw,
    cx: float,
    cy: float,
    size: float,
    color: Tuple[int, int, int, int],
    width: int,
) -> None:
    h = size * 0.5
    for a, b in [((cx - h, cy - h), (cx + h, cy + h)), ((cx + h, cy - h), (cx - h, cy + h))]:
        draw.line([a, b], fill=color, width=width)
        r = width / 2.0
        draw.ellipse([a[0] - r, a[1] - r, a[0] + r, a[1] + r], fill=color)
        draw.ellipse([b[0] - r, b[1] - r, b[0] + r, b[1] + r], fill=color)


def draw_soft_sweep(
    glow_draw: ImageDraw.ImageDraw,
    beam_x: float,
    accent: Tuple[int, int, int],
    alpha: int,
) -> None:
    """Angled soft OLED sheen band drawn strictly on the blur glow layer."""
    if alpha <= 0:
        return
    skew = 18.0
    hw = 16.0
    pts = [
        (beam_x - hw + skew, 0),
        (beam_x + hw + skew, 0),
        (beam_x + hw - skew, DRAW_H),
        (beam_x - hw - skew, DRAW_H),
    ]
    glow_draw.polygon(pts, fill=accent + (alpha,))


def composite_glow_and_fg(
    bg: Image.Image,
    draw_fn: Callable[[ImageDraw.ImageDraw, ImageDraw.ImageDraw], None],
) -> Image.Image:
    glow = Image.new("RGBA", (DRAW_W, DRAW_H), (0, 0, 0, 0))
    fg = Image.new("RGBA", (DRAW_W, DRAW_H), (0, 0, 0, 0))
    draw_fn(ImageDraw.Draw(glow), ImageDraw.Draw(fg))
    glow = glow.filter(ImageFilter.GaussianBlur(radius=4.5))
    combined = Image.alpha_composite(bg, glow)
    combined = Image.alpha_composite(combined, fg)
    return combined.convert("RGB").resize((OUT_W, OUT_H), Image.Resampling.LANCZOS)


# --- Smooth Seamless Mood Choreographies ------------------------------------


def render_idle(accent: Tuple[int, int, int]) -> Tuple[List[Image.Image], List[int]]:
    # 44 frames (~3.1s): Happy ^ ^ + blush -> blink bridge -> round eyes + glance + :3 + star -> blink bridge -> ^ ^
    frames, durations = [], []
    n = 44
    eye_gap = 40.0
    lx, rx = DRAW_W / 2 - eye_gap, DRAW_W / 2 + eye_gap
    fg_c = accent + (255,)
    glow_c = accent + (105,)

    for i in range(n):
        t = i / n
        bob_y = math.sin(t * 2 * math.pi * 2) * 2.8
        bg = make_background(accent, math.sin(t * 2 * math.pi) * 0.015)

        def paint(gd: ImageDraw.ImageDraw, fd: ImageDraw.ImageDraw) -> None:
            ey = DRAW_H * 0.43 + bob_y
            my = DRAW_H * 0.67 + bob_y

            # Happy ^ ^ phase (0..10 and 38..43) with blink bridges centered at 11 and 37
            if i <= 9 or i >= 39:
                if i <= 9:
                    arch = lerp(14.0, 9.0, smoothstep(max(0.0, (i - 7) / 3.0)))
                    blush_a = int(lerp(175, 90, smoothstep(max(0.0, (i - 7) / 3.0))))
                else:
                    arch = lerp(9.0, 14.0, smoothstep((i - 39) / 4.0))
                    blush_a = int(lerp(90, 175, smoothstep((i - 39) / 4.0)))
                for d, c in ((gd, glow_c), (fd, fg_c)):
                    draw_round_arc(d, lx, ey + 5, 19, arch, True, c, 10)
                    draw_round_arc(d, rx, ey + 5, 19, arch, True, c, 10)
                    draw_round_arc(d, DRAW_W / 2, my - 2, 18, 9, False, c, 8)
                fd.ellipse([lx - 26, my - 6, lx - 10, my + 6], fill=BLUSH_PINK + (blush_a,))
                fd.ellipse([rx + 10, my - 6, rx + 26, my + 6], fill=BLUSH_PINK + (blush_a,))
            elif i in (10, 11, 12, 36, 37, 38):
                # Smooth blink bridge morphing between ^ ^ and round eyes
                center = 11 if i <= 12 else 37
                open_r = blink_factor(i, center)
                h = max(5.0, 26.0 * open_r)
                for d, c in ((gd, glow_c), (fd, fg_c)):
                    draw_capsule(d, lx, ey + 1, 26, h, c)
                    draw_capsule(d, rx, ey + 1, 26, h, c)
                    draw_round_arc(d, DRAW_W / 2, my - 2, 17, 8, False, c, 8)
            else:
                # Round eyes + smooth glance + cat smile morph + star twinkle (13..35)
                p = (i - 13) / 22.0
                gx = math.sin(p * 2 * math.pi) * 7.5
                open_r = blink_factor(i, 21)
                h = max(5.0, 26.0 * open_r)
                cat_blend = smoothstep(min(1.0, (i - 18) / 4.0)) * smoothstep(min(1.0, (35 - i) / 4.0))
                star_r = max(0.0, math.sin(max(0.0, (i - 20) / 14.0) * math.pi)) * 13.0 if 20 <= i <= 34 else 0.0
                for d, c in ((gd, glow_c), (fd, fg_c)):
                    draw_capsule(d, lx + gx, ey, 25, h, c)
                    draw_capsule(d, rx + gx, ey, 25, h, c)
                    if cat_blend > 0.45:
                        draw_cat_mouth(d, DRAW_W / 2 + gx * 0.6, my - 1, 30, 12 * cat_blend + 3, c, 8)
                    else:
                        draw_round_arc(d, DRAW_W / 2 + gx * 0.6, my - 2, 16, 8, False, c, 8)
                if star_r > 2.0:
                    draw_star(gd, rx + 34, ey - 20, star_r * 1.15, STAR_GOLD + (110,))
                    draw_star(fd, rx + 34, ey - 20, star_r, STAR_GOLD + (255,))

        frames.append(composite_glow_and_fg(bg, paint))
        durations.append(65 if i in (10, 11, 12, 20, 21, 22, 36, 37, 38) else 72)
    return frames, durations


def render_light_workload(accent: Tuple[int, int, int]) -> Tuple[List[Image.Image], List[int]]:
    # 42 frames (~3.0s): Curious asymmetric eyes -> glance -> smooth wink squash -> blink bridge -> curious
    frames, durations = [], []
    n = 42
    eye_gap = 40.0
    lx, rx = DRAW_W / 2 - eye_gap, DRAW_W / 2 + eye_gap
    fg_c = accent + (255,)
    glow_c = accent + (105,)

    for i in range(n):
        t = i / n
        bob_y = math.sin(t * 2 * math.pi * 2) * 2.4
        bg = make_background(accent, math.sin(t * 2 * math.pi) * 0.015)

        def paint(gd: ImageDraw.ImageDraw, fd: ImageDraw.ImageDraw) -> None:
            ey = DRAW_H * 0.43 + bob_y
            my = DRAW_H * 0.68 + bob_y

            if i <= 11 or i >= 35:
                gx = math.sin(max(0.0, (i - 4) / 7.0) * math.pi) * 5.0 if 4 <= i <= 11 else 0.0
                for d, c in ((gd, glow_c), (fd, fg_c)):
                    draw_capsule(d, lx + gx, ey, 27, 27, c)
                    draw_capsule(d, rx + gx, ey, 20, 20, c)
                    d.ellipse([DRAW_W / 2 + gx * 0.5 - 9, my - 9, DRAW_W / 2 + gx * 0.5 + 9, my + 9], outline=c, width=7)
            elif i in (12, 13, 33, 34):
                # Smooth blink/squash bridge out of and back into curious
                open_r = 0.55 if i in (12, 34) else 0.20
                for d, c in ((gd, glow_c), (fd, fg_c)):
                    draw_capsule(d, lx, ey, 26, max(5.0, 25.0 * open_r), c)
                    draw_capsule(d, rx, ey, 22, max(5.0, 20.0 * open_r), c)
                    draw_capsule(d, DRAW_W / 2, my, 16, 7, c)
            elif i <= 25:
                # Playful wink: right eye smoothly squashes into ^ and opens
                p = (i - 14) / 11.0
                wink_amt = math.sin(p * math.pi)
                for d, c in ((gd, glow_c), (fd, fg_c)):
                    draw_capsule(d, lx, ey - wink_amt * 1.5, 26, 26, c)
                    if wink_amt > 0.35:
                        draw_round_arc(d, rx, ey + 4 - wink_amt * 1.5, 19, 6.0 + 7.5 * wink_amt, True, c, 10)
                    else:
                        draw_capsule(d, rx, ey, 24, max(6.0, 22.0 * (1.0 - wink_amt)), c)
                    draw_round_arc(d, DRAW_W / 2, my - 3, 18, 9, False, c, 8)
            else:
                # Blink at 28..30 into :3 cat smile
                open_r = blink_factor(i, 29)
                for d, c in ((gd, glow_c), (fd, fg_c)):
                    draw_capsule(d, lx, ey, 24, max(5.0, 24.0 * open_r), c)
                    draw_capsule(d, rx, ey, 24, max(5.0, 24.0 * open_r), c)
                    draw_cat_mouth(d, DRAW_W / 2, my - 1, 28, 11, c, 8)

        frames.append(composite_glow_and_fg(bg, paint))
        durations.append(62 if i in (12, 13, 28, 29, 30, 33, 34) else 74)
    return frames, durations


def render_heavy_workload(accent: Tuple[int, int, int]) -> Tuple[List[Image.Image], List[int]]:
    # 44 frames (~3.2s): Thinking raised brow -> smooth morph to horizontal scan L/R -> natural blink -> smooth raise
    frames, durations = [], []
    n = 44
    eye_gap = 40.0
    lx, rx = DRAW_W / 2 - eye_gap, DRAW_W / 2 + eye_gap
    fg_c = accent + (255,)
    glow_c = accent + (105,)

    for i in range(n):
        t = i / n
        bg = make_background(accent, math.sin(t * 2 * math.pi) * 0.02)
        ey = DRAW_H * 0.44
        my = DRAW_H * 0.69

        def paint(gd: ImageDraw.ImageDraw, fd: ImageDraw.ImageDraw) -> None:
            if i < 12:
                # Classic thinking pose with subtle gaze drift
                k_out = smoothstep(max(0.0, (i - 7) / 5.0))
                gx = math.sin((i / 12.0) * math.pi) * 5.0
                lh = lerp(22.0, 17.0, k_out)
                rh = lerp(15.0, 17.0, k_out)
                ry_off = lerp(-6.0, 0.0, k_out)
                mx = lerp(6.0, 0.0, k_out)
                for d, c in ((gd, glow_c), (fd, fg_c)):
                    draw_capsule(d, lx + gx, ey, 26, lh, c)
                    draw_capsule(d, rx + gx, ey + ry_off, 26, rh, c)
                    draw_capsule(d, DRAW_W / 2 + mx + gx * 0.4, my, 25, 8, c)
            elif i < 32:
                # Focused horizontal scan L <-> R with squint pulse
                p = (i - 12) / 20.0
                gx = math.sin(p * 2 * math.pi) * 10.5
                sq = 15.0 + 3.0 * math.cos(p * 2 * math.pi)
                for d, c in ((gd, glow_c), (fd, fg_c)):
                    draw_capsule(d, lx + gx, ey, 28, sq, c)
                    draw_capsule(d, rx + gx, ey, 28, sq, c)
                    draw_capsule(d, DRAW_W / 2 + gx * 0.4, my, 26, 7, c)
            else:
                # Natural blink at 34..36 while smoothly lifting right brow back to Frame 0
                k = smoothstep((i - 32) / 11.0)
                open_r = blink_factor(i, 35)
                lh = max(5.0, lerp(16.0, 22.0, k) * open_r)
                rh = max(5.0, lerp(16.0, 15.0, k) * open_r)
                ry_off = lerp(0.0, -6.0, k)
                for d, c in ((gd, glow_c), (fd, fg_c)):
                    draw_capsule(d, lx, ey, 26, lh, c)
                    draw_capsule(d, rx, ey + ry_off, 26, rh, c)
                    draw_capsule(d, DRAW_W / 2 + 6.0 * k, my, lerp(26.0, 24.0, k), 8, c)

        frames.append(composite_glow_and_fg(bg, paint))
        durations.append(62 if 33 <= i <= 37 else 74)
    return frames, durations


def render_running(accent: Tuple[int, int, int]) -> Tuple[List[Image.Image], List[int]]:
    # 40 frames (~2.7s): Clean Frame 0 visor eyes + smooth angled OLED sheen sweep + continuous 3-dot wave + blink
    frames, durations = [], []
    n = 40
    eye_gap = 40.0
    lx, rx = DRAW_W / 2 - eye_gap, DRAW_W / 2 + eye_gap
    fg_c = accent + (255,)
    glow_c = accent + (120,)

    for i in range(n):
        t = i / n
        # Start beam smoothly off-edge on Frame 0 so static/DND Frame 0 is super crisp
        sweep = -math.cos(t * 2 * math.pi)  # -1 (left edge) -> +1 (right edge) -> -1
        beam_x = DRAW_W / 2 + sweep * 124.0
        gx = math.sin(t * 2 * math.pi) * 5.5
        edge_fade = max(0.0, 1.0 - max(0.0, abs(beam_x - DRAW_W / 2) - 86.0) / 38.0)
        sheen_alpha = int(round(78 * edge_fade))
        bg = make_background(accent, 0.015 + 0.02 * edge_fade)

        def paint(gd: ImageDraw.ImageDraw, fd: ImageDraw.ImageDraw) -> None:
            ey = DRAW_H * 0.43
            my = DRAW_H * 0.69
            draw_soft_sweep(gd, beam_x, accent, sheen_alpha)
            eh = max(5.5, 17.0 * blink_factor(i, 20))
            for d, c in ((gd, glow_c), (fd, fg_c)):
                draw_capsule(d, lx + gx, ey, 30, eh, c)
                draw_capsule(d, rx + gx, ey, 30, eh, c)
            # Continuous sine-wave pulse across 3 progress dots
            for idx, dx in enumerate((-16.0, 0.0, 16.0)):
                phase = t * 2 * math.pi * 2 - idx * 1.15
                w = 0.5 + 0.5 * math.sin(phase)
                r = 4.2 + 2.4 * w
                alpha = int(125 + 130 * w)
                cx_dot = DRAW_W / 2 + dx
                fd.ellipse([cx_dot - r, my - r, cx_dot + r, my + r], fill=accent + (alpha,))

        frames.append(composite_glow_and_fg(bg, paint))
        durations.append(62 if 18 <= i <= 22 else 68)
    return frames, durations


def render_success(accent: Tuple[int, int, int]) -> Tuple[List[Image.Image], List[int]]:
    # 40 frames (~2.8s): Smooth sinusoidal bounce (no cusp) + squash/stretch + twinkling stars
    frames, durations = [], []
    n = 40
    eye_gap = 40.0
    lx, rx = DRAW_W / 2 - eye_gap, DRAW_W / 2 + eye_gap
    fg_c = accent + (255,)
    glow_c = accent + (115,)

    for i in range(n):
        t = i / n
        wave = 0.5 * (1.0 - math.cos(t * 2 * math.pi * 2))  # 0 -> 1 -> 0 smoothly
        bounce = -wave * 6.5 + 2.0
        arch = 13.5 + wave * 2.5
        bg = make_background(accent, 0.015 + 0.025 * wave)

        def paint(gd: ImageDraw.ImageDraw, fd: ImageDraw.ImageDraw) -> None:
            ey = DRAW_H * 0.43 + bounce
            my = DRAW_H * 0.67 + bounce * 0.72
            for d, c in ((gd, glow_c), (fd, fg_c)):
                draw_round_arc(d, lx, ey + 5, 20, arch, True, c, 11)
                draw_round_arc(d, rx, ey + 5, 20, arch, True, c, 11)
                draw_round_arc(d, DRAW_W / 2, my - 3, 20, 10.5 + wave * 1.5, False, c, 9)
            blush_a = int(145 + 60 * wave)
            fd.ellipse([lx - 26, my - 6, lx - 10, my + 6], fill=BLUSH_PINK + (blush_a,))
            fd.ellipse([rx + 10, my - 6, rx + 26, my + 6], fill=BLUSH_PINK + (blush_a,))

            s1 = max(0.0, math.sin(t * 2 * math.pi)) ** 1.3 * 13.5
            s2 = max(0.0, math.sin((t + 0.5) * 2 * math.pi)) ** 1.3 * 13.0
            if s1 > 2.0:
                draw_star(gd, 28, 32, s1 * 1.2, STAR_GOLD + (120,))
                draw_star(fd, 28, 32, s1, STAR_GOLD + (255,))
            if s2 > 2.0:
                draw_star(gd, DRAW_W - 28, 32, s2 * 1.2, STAR_GOLD + (120,))
                draw_star(fd, DRAW_W - 28, 32, s2, STAR_GOLD + (255,))

        frames.append(composite_glow_and_fg(bg, paint))
        durations.append(70)
    return frames, durations


def render_attention(accent: Tuple[int, int, int]) -> Tuple[List[Image.Image], List[int]]:
    # 44 frames (~3.1s): Alert O O -> glance -> 5-frame blink bridge -> sweat drop slide -> 5-frame blink bridge -> O O
    frames, durations = [], []
    n = 44
    eye_gap = 40.0
    lx, rx = DRAW_W / 2 - eye_gap, DRAW_W / 2 + eye_gap
    fg_c = accent + (255,)
    glow_c = accent + (110,)

    for i in range(n):
        t = i / n
        nudge_y = math.sin(t * 2 * math.pi * 3) * 2.0
        bg = make_background(accent, 0.02 * abs(math.sin(t * 2 * math.pi * 2)))

        def paint(gd: ImageDraw.ImageDraw, fd: ImageDraw.ImageDraw) -> None:
            ey = DRAW_H * 0.43 + nudge_y
            my = DRAW_H * 0.70 + nudge_y
            if i <= 14 or i >= 39:
                gx = math.sin(((i - 4) / 10.0) * 2 * math.pi) * 6.5 if 4 <= i <= 14 else 0.0
                for d, c in ((gd, glow_c), (fd, fg_c)):
                    d.ellipse([lx + gx - 14, ey - 14, lx + gx + 14, ey + 14], outline=c, width=9)
                    d.ellipse([rx + gx - 14, ey - 14, rx + gx + 14, ey + 14], outline=c, width=9)
                    d.ellipse([DRAW_W / 2 + gx * 0.4 - 7, my - 8, DRAW_W / 2 + gx * 0.4 + 7, my + 8], fill=c)
            elif i in (15, 16, 17, 36, 37, 38):
                # Natural blink bridge morphing between hollow O O and focused sweat-drop eyes
                center = 16 if i <= 17 else 37
                open_r = blink_factor(i, center)
                eh = max(5.5, 25.0 * open_r)
                for d, c in ((gd, glow_c), (fd, fg_c)):
                    draw_capsule(d, lx, ey, 24, eh, c)
                    draw_capsule(d, rx, ey, 24, eh, c)
                    draw_capsule(d, DRAW_W / 2, my, 20, 8, c)
            else:
                # Focused sweat-drop urgency phase (18..35)
                p = (i - 18) / 17.0
                for d, c in ((gd, glow_c), (fd, fg_c)):
                    draw_capsule(d, lx, ey, 22, 24, c)
                    draw_capsule(d, rx, ey, 22, 24, c)
                    draw_capsule(d, DRAW_W / 2, my, 24, 8, c)
                drop_y = 24 + (p ** 1.35) * 48.0
                drop_scale = smoothstep(min(1.0, p * 4.0))
                drop_a = int(255 * drop_scale * min(1.0, (1.0 - p) * 3.5))
                if drop_a > 20:
                    w = 13.0 * (0.65 + 0.35 * drop_scale)
                    h = 20.0 * (0.65 + 0.35 * drop_scale)
                    draw_droplet(gd, rx + 30, drop_y, w + 2, h + 2, TEAR_BLUE + (int(drop_a * 0.45),))
                    draw_droplet(fd, rx + 30, drop_y, w, h, TEAR_BLUE + (drop_a,))

        frames.append(composite_glow_and_fg(bg, paint))
        durations.append(60 if i in (15, 16, 17, 36, 37, 38) else 72)
    return frames, durations


def render_error(accent: Tuple[int, int, int]) -> Tuple[List[Image.Image], List[int]]:
    # 40 frames (~2.8s): Angry brows + damped shake -> 3-frame squash bridge -> dizzy X X wobble -> squash bridge -> angry
    frames, durations = [], []
    n = 40
    eye_gap = 40.0
    lx, rx = DRAW_W / 2 - eye_gap, DRAW_W / 2 + eye_gap
    fg_c = accent + (255,)
    glow_c = accent + (120,)

    for i in range(n):
        t = i / n
        pulse = 0.03 * abs(math.sin(t * 2 * math.pi * 2))
        bg = make_background(accent, pulse)
        shake_env = math.sin(max(0.0, (i - 3) / 11.0) * math.pi) if (3 <= i <= 14) else 0.0
        shake_x = math.sin(i * 2.1) * 3.5 * shake_env
        shake_y = math.cos(i * 2.7) * 2.0 * shake_env

        def paint(gd: ImageDraw.ImageDraw, fd: ImageDraw.ImageDraw) -> None:
            ey = DRAW_H * 0.42 + shake_y
            my = DRAW_H * 0.69 + shake_y
            if i <= 15 or i >= 35:
                for d, c in ((gd, glow_c), (fd, fg_c)):
                    draw_capsule(d, lx + shake_x, ey, 28, 13, c, angle_deg=24)
                    draw_capsule(d, rx + shake_x, ey, 28, 13, c, angle_deg=-24)
                    draw_round_arc(d, DRAW_W / 2 + shake_x, my + 6, 18, 10, True, c, 9)
            elif i in (16, 17, 33, 34):
                # Crisp squash-blink bridge between angry brows and dizzy X X
                for d, c in ((gd, glow_c), (fd, fg_c)):
                    draw_capsule(d, lx, ey, 28, 8, c)
                    draw_capsule(d, rx, ey, 28, 8, c)
                    draw_capsule(d, DRAW_W / 2, my + 2, 26, 8, c)
            else:
                p = (i - 18) / 15.0
                wob = math.sin(p * 2 * math.pi) * 4.0
                for d, c in ((gd, glow_c), (fd, fg_c)):
                    draw_cross_eye(d, lx, ey + wob, 22, c, 9)
                    draw_cross_eye(d, rx, ey - wob, 22, c, 9)
                    draw_capsule(d, DRAW_W / 2, my, 28, 8, c, angle_deg=-12 + wob * 2)

        frames.append(composite_glow_and_fg(bg, paint))
        durations.append(58 if i in (16, 17, 33, 34) else (64 if 3 <= i <= 14 else 72))
    return frames, durations


def render_missed(accent: Tuple[int, int, int]) -> Tuple[List[Image.Image], List[int]]:
    # 44 frames (~3.2s): Drooping crying eyes + sad blink + staggered swelling/falling tears
    frames, durations = [], []
    n = 44
    eye_gap = 40.0
    lx, rx = DRAW_W / 2 - eye_gap, DRAW_W / 2 + eye_gap
    fg_c = accent + (255,)
    glow_c = accent + (110,)

    for i in range(n):
        t = i / n
        shiver_x = math.sin(t * 2 * math.pi * 6) * 1.4
        bob_y = math.sin(t * 2 * math.pi * 2) * 2.0
        bg = make_background(accent, 0.02 * abs(math.sin(t * 2 * math.pi)))
        eh = max(5.5, 10.5 * blink_factor(i, 22))

        def paint(gd: ImageDraw.ImageDraw, fd: ImageDraw.ImageDraw) -> None:
            ey = DRAW_H * 0.39 + bob_y
            my = DRAW_H * 0.72 + bob_y
            for d, c in ((gd, glow_c), (fd, fg_c)):
                draw_capsule(d, lx + shiver_x, ey, 26, eh, c, angle_deg=-10)
                draw_capsule(d, rx + shiver_x, ey, 26, eh, c, angle_deg=10)
                draw_round_arc(d, DRAW_W / 2 + shiver_x, my + 4, 18, 10, True, c, 8)
            for phase_off, ex in ((0.0, lx + 4), (0.5, rx - 4)):
                p = (t + phase_off) % 1.0
                swell = smoothstep(min(1.0, p / 0.25))
                fall_p = max(0.0, (p - 0.20) / 0.80)
                ty = ey + 13 + (fall_p ** 1.4) * 56.0
                alpha = int(235 * min(1.0, p * 4.5) * min(1.0, (1.0 - p) * 3.0))
                if alpha > 20:
                    w = 12.0 * (0.6 + 0.4 * swell)
                    h = 18.0 * (0.6 + 0.4 * swell)
                    draw_droplet(gd, ex, ty, w + 2, h + 2, TEAR_BLUE + (int(alpha * 0.45),))
                    draw_droplet(fd, ex, ty, w, h, TEAR_BLUE + (alpha,))

        frames.append(composite_glow_and_fg(bg, paint))
        durations.append(72)
    return frames, durations


RENDERERS = {
    "idle": render_idle,
    "lightWorkload": render_light_workload,
    "heavyWorkload": render_heavy_workload,
    "running": render_running,
    "success": render_success,
    "attention": render_attention,
    "error": render_error,
    "missed": render_missed,
}


def save_gif(frames: List[Image.Image], durations: List[int], path: Path) -> None:
    quantized = [
        f.quantize(colors=64, method=Image.Quantize.MEDIANCUT, dither=Image.Dither.NONE)
        for f in frames
    ]
    quantized[0].save(
        path,
        format="GIF",
        save_all=True,
        append_images=quantized[1:],
        duration=durations,
        loop=0,
        optimize=True,
        disposal=2,
    )


def build_contact_sheet(all_frames: dict[str, List[Image.Image]], preview_path: Path) -> None:
    cols = 8
    cell_w, cell_h = OUT_W, OUT_H
    pad_x, pad_y = 10, 16
    label_w = 136
    row_h = cell_h + pad_y
    sheet_w = label_w + cols * (cell_w + pad_x) + 170
    sheet_h = 28 + len(MOODS) * row_h

    sheet = Image.new("RGB", (sheet_w, sheet_h), (18, 20, 26))
    draw = ImageDraw.Draw(sheet)

    for r_idx, (mood, hex_val) in enumerate(MOODS):
        y = 16 + r_idx * row_h
        accent = hex_to_rgb(hex_val)
        draw.text((14, y + 30), f"{mood}", fill=accent)
        frames = all_frames[mood]
        for c_idx in range(cols):
            f_idx = int((c_idx / cols) * len(frames))
            x = label_w + c_idx * (cell_w + pad_x)
            draw.rounded_rectangle([x - 2, y - 2, x + cell_w + 1, y + cell_h + 1], radius=9, outline=accent, width=2)
            sheet.paste(frames[f_idx], (x, y))

        # 1x Notch pill mockup (#000000 background, 24x16 face, orange "13" badge)
        nx = label_w + cols * (cell_w + pad_x) + 18
        ny = y + 26
        draw.rounded_rectangle([nx - 6, ny - 4, nx + 74, ny + 22], radius=8, fill=(0, 0, 0))
        notch_thumb = frames[0].resize((24, 16), Image.Resampling.LANCZOS)
        draw.rounded_rectangle([nx - 1, ny - 1, nx + 24, ny + 16], radius=4, outline=accent, width=1)
        sheet.paste(notch_thumb, (nx, ny))
        draw.text((nx + 48, ny + 2), "13", fill=(245, 158, 11))

        # 1x Header bar mockup (#14171F background, 28x19 face)
        hx = nx + 90
        hy = y + 24
        draw.rounded_rectangle([hx - 6, hy - 4, hx + 34, hy + 23], radius=6, fill=(20, 23, 31))
        header_thumb = frames[0].resize((28, 19), Image.Resampling.LANCZOS)
        draw.rounded_rectangle([hx - 1, hy - 1, hx + 28, hy + 19], radius=4, outline=accent, width=1)
        sheet.paste(header_thumb, (hx, hy))

    preview_path.parent.mkdir(parents=True, exist_ok=True)
    sheet.save(preview_path, format="PNG")


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--out",
        default="Sources/TodoNotch/Resources/RobotGIFs",
        help="Output directory for mood GIFs",
    )
    parser.add_argument("--preview", default="", help="Optional contact sheet PNG path")
    args = parser.parse_args()

    out_dir = Path(args.out)
    out_dir.mkdir(parents=True, exist_ok=True)

    all_frames: dict[str, List[Image.Image]] = {}
    for mood, hex_val in MOODS:
        accent = hex_to_rgb(hex_val)
        frames, durations = RENDERERS[mood](accent)
        save_gif(frames, durations, out_dir / f"{mood}.gif")
        all_frames[mood] = frames
        total_ms = sum(durations)
        size_kb = (out_dir / f"{mood}.gif").stat().st_size / 1024
        print(f"Generated {mood}.gif: {len(frames)} frames, {total_ms}ms, {size_kb:.1f} KB")

    if args.preview:
        build_contact_sheet(all_frames, Path(args.preview))
        print(f"Saved preview contact sheet: {args.preview}")


if __name__ == "__main__":
    main()
