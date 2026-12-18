#!/usr/bin/env python3
"""Generate the package icon (spk/temporal/src/temporal.png, 256x256).

Original artwork (midnight-indigo rounded tile with a luminous cyan/white
durable-workflow timeline loop), not the official Temporal logo.
Zero external dependencies (uses Python standard library only).

Usage: python3 scripts/make-icon.py [output.png]
"""
import math
import os
import struct
import sys
import zlib


def clamp(v, lo=0.0, hi=1.0):
    return lo if v < lo else (hi if v > hi else v)


def smoothstep(edge0, edge1, x):
    t = clamp((x - edge0) / (edge1 - edge0))
    return t * t * (3.0 - 2.0 * t)


def sd_rounded_box(px, py, bx, by, r):
    qx = abs(px) - bx + r
    qy = abs(py) - by + r
    return math.hypot(max(qx, 0.0), max(qy, 0.0)) + min(max(qx, qy), 0.0) - r


def sd_segment(px, py, ax, ay, bx, by):
    pax, pay = px - ax, py - ay
    bax, bay = bx - ax, by - ay
    h = clamp((pax * bax + pay * bay) / (bax * bax + bay * bay))
    return math.hypot(pax - bax * h, pay - bay * h)


def sd_ring(px, py, cx, cy, radius, thickness):
    return abs(math.hypot(px - cx, py - cy) - radius) - thickness


def write_png(path, width, height, rgba_bytes):
    def chunk(tag, data):
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", crc)

    raw = bytearray()
    stride = width * 4
    for y in range(height):
        raw.append(0)  # filter type 0 (None)
        raw.extend(rgba_bytes[y * stride : (y + 1) * stride])

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    png = bytearray(b"\x89PNG\r\n\x1a\n")
    png.extend(chunk(b"IHDR", ihdr))
    png.extend(chunk(b"IDAT", zlib.compress(bytes(raw), level=9)))
    png.extend(chunk(b"IEND", b""))

    parent = os.path.dirname(path)
    if parent:
        os.makedirs(parent, exist_ok=True)
    with open(path, "wb") as f:
        f.write(png)


def render_icon(size=256):
    # Supersampling offsets (2x2 rotated grid)
    samples = ((-0.25, -0.25), (0.25, -0.25), (-0.25, 0.25), (0.25, 0.25))
    buf = bytearray(size * size * 4)
    idx = 0

    for y in range(size):
        for x in range(size):
            ar = ag = ab = aa = 0.0
            for ox, oy in samples:
                # Normalized coordinates in [-1, 1]
                nx = ((x + 0.5 + ox) / size) * 2.0 - 1.0
                ny = ((y + 0.5 + oy) / size) * 2.0 - 1.0

                # Rounded square background tile
                d_tile = sd_rounded_box(nx, ny, 0.90, 0.90, 0.36)
                tile_alpha = 1.0 - smoothstep(-0.01, 0.01, d_tile)
                if tile_alpha <= 0.0:
                    continue

                # Deep midnight-indigo to slate-violet radial/linear gradient
                g = clamp((ny + 1.0) * 0.5 * 0.75 + (nx + 1.0) * 0.5 * 0.25)
                bg_r = 22.0 * (1.0 - g) + 39.0 * g
                bg_g = 26.0 * (1.0 - g) + 46.0 * g
                bg_b = 58.0 * (1.0 - g) + 102.0 * g

                # Subtle inner glow near center
                dist_c = math.hypot(nx, ny)
                glow = math.exp(-dist_c * dist_c * 3.2) * 0.22
                bg_r += 56.0 * glow
                bg_g += 189.0 * glow
                bg_b += 248.0 * glow

                # Subtle inner rim highlight
                rim = 1.0 - smoothstep(0.0, 0.035, abs(d_tile + 0.035))
                bg_r += 110.0 * rim * 0.25
                bg_g += 150.0 * rim * 0.25
                bg_b += 255.0 * rim * 0.25

                r, g_c, b = bg_r, bg_g, bg_b

                # Outer orbital workflow ring (cyan-violet gradient)
                d_orbit = sd_ring(nx, ny, 0.0, 0.0, 0.54, 0.048)
                # Leave two clean diagonal gaps to evoke continuous execution flow
                ang = math.atan2(ny, nx)
                gap1 = abs(math.sin(ang - math.pi * 0.25))
                if gap1 < 0.20:
                    d_orbit = max(d_orbit, 0.04)
                orbit_cov = 1.0 - smoothstep(-0.008, 0.008, d_orbit)
                if orbit_cov > 0.0:
                    t_c = clamp((nx + 0.6) / 1.2)
                    or_r = 56.0 * (1.0 - t_c) + 139.0 * t_c
                    or_g = 189.0 * (1.0 - t_c) + 148.0 * t_c
                    or_b = 248.0 * (1.0 - t_c) + 255.0 * t_c
                    r = r * (1.0 - orbit_cov) + or_r * orbit_cov
                    g_c = g_c * (1.0 - orbit_cov) + or_g * orbit_cov
                    b = b * (1.0 - orbit_cov) + or_b * orbit_cov

                # Crisp geometric "T" + workflow nodes in pure white
                d_top = sd_segment(nx, ny, -0.34, -0.24, 0.34, -0.24) - 0.068
                d_stem = sd_segment(nx, ny, 0.0, -0.24, 0.0, 0.34) - 0.068
                d_t = min(d_top, d_stem)
                t_cov = 1.0 - smoothstep(-0.008, 0.008, d_t)
                if t_cov > 0.0:
                    r = r * (1.0 - t_cov) + 255.0 * t_cov
                    g_c = g_c * (1.0 - t_cov) + 255.0 * t_cov
                    b = b * (1.0 - t_cov) + 255.0 * t_cov

                # Two accent execution-node dots on the orbital ring
                d_n1 = math.hypot(nx - 0.382, ny + 0.382) - 0.088
                d_n2 = math.hypot(nx + 0.382, ny - 0.382) - 0.088
                d_nodes = min(d_n1, d_n2)
                n_cov = 1.0 - smoothstep(-0.008, 0.008, d_nodes)
                if n_cov > 0.0:
                    r = r * (1.0 - n_cov) + 56.0 * n_cov
                    g_c = g_c * (1.0 - n_cov) + 220.0 * n_cov
                    b = b * (1.0 - n_cov) + 255.0 * n_cov

                ar += r * tile_alpha
                ag += g_c * tile_alpha
                ab += b * tile_alpha
                aa += tile_alpha

            inv = 1.0 / len(samples)
            aa *= inv
            if aa > 1e-6:
                buf[idx] = int(clamp(ar * inv / aa, 0.0, 255.0) + 0.5)
                buf[idx + 1] = int(clamp(ag * inv / aa, 0.0, 255.0) + 0.5)
                buf[idx + 2] = int(clamp(ab * inv / aa, 0.0, 255.0) + 0.5)
                buf[idx + 3] = int(clamp(aa * 255.0, 0.0, 255.0) + 0.5)
            idx += 4

    return bytes(buf)


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else "spk/temporal/src/temporal.png"
    rgba = render_icon(256)
    write_png(out, 256, 256, rgba)
    print(out)


if __name__ == "__main__":
    main()
