#!/usr/bin/env python3
"""Deterministic 4096x2048 Earth texture baker for ChatCinema World Pulse (b17+).

Uses real high-vertex Natural Earth 50m TopoJSON (countries-50m.json, >80,000 vertices)
combined with 4096x2048 earth-topo-bathy.webp terrain/bathymetry and 4096x2048
NASA-derived night city lights to bake three cohesive tactical dark-mode maps:
  1. earth_diffuse_night_4k.jpg  (deep charcoal ocean + dark graphite land + crisp cyan coastlines + subtle 15 deg grid)
  2. earth_specular_4k.jpg       (exact 50m land/sea specular separation mask)
  3. earth_night_lights_4k.jpg   (land-masked warm gold urban clusters for UTC terminator shader)

Usage:
  bake_earth_textures_4k.py --verify
  bake_earth_textures_4k.py --bake --night-lights /tmp/wm_night_probe.jpg
"""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import sys

WIDTH = 4096
HEIGHT = 2048
MIN_VERTICES = 30000

REPO_ROOT = Path(__file__).resolve().parents[1]
RESOURCES_DIR = REPO_ROOT / "NativeClient" / "Resources"
import os

DEFAULT_TOPO = Path(os.environ.get("WORLD_TOPO_JSON", "data/countries-50m.json"))
DEFAULT_TOPO_BATHY = Path(os.environ.get("WORLD_TOPO_BATHY", "data/earth-topo-bathy.webp"))
DEFAULT_NIGHT_LIGHTS = Path(os.environ.get("WORLD_NIGHT_LIGHTS", "data/earth-night.jpg"))
META_PATH = RESOURCES_DIR / "earth_textures_manifest.json"


def _decode_arcs(topo: dict) -> list[list[tuple[float, float]]]:
    tx, ty = topo["transform"]["translate"]
    sx, sy = topo["transform"]["scale"]
    decoded = []
    for arc in topo["arcs"]:
        x = 0
        y = 0
        pts = []
        for dx, dy in arc:
            x += dx
            y += dy
            lon = x * sx + tx
            lat = y * sy + ty
            pts.append((lon, lat))
        decoded.append(pts)
    return decoded


def _stitch_ring(arc_indices: list[int], decoded_arcs: list[list[tuple[float, float]]]) -> list[tuple[float, float]]:
    ring: list[tuple[float, float]] = []
    for idx in arc_indices:
        if idx >= 0:
            seg = decoded_arcs[idx]
        else:
            seg = list(reversed(decoded_arcs[~idx]))
        if not ring:
            ring.extend(seg)
        else:
            ring.extend(seg[1:])
    return ring


def _lonlat_to_px(lon: float, lat: float) -> tuple[float, float]:
    # Equirectangular projection matching SceneKit SCNSphere UV (u=0 at -180 deg, v=0 at +90 deg top).
    x = (lon + 180.0) / 360.0 * (WIDTH - 1)
    y = (90.0 - lat) / 180.0 * (HEIGHT - 1)
    return x, y


def _split_antimeridian_segments(ring: list[tuple[float, float]]) -> list[list[tuple[float, float]]]:
    """Split line segments crossing +/-180 deg so strokes never shoot horizontally across the map."""
    if len(ring) < 2:
        return []
    chunks: list[list[tuple[float, float]]] = []
    cur = [ring[0]]
    for i in range(1, len(ring)):
        prev_lon, _ = ring[i - 1]
        lon, _ = ring[i]
        if abs(lon - prev_lon) > 180.0:
            if len(cur) >= 2:
                chunks.append(cur)
            cur = [ring[i]]
        else:
            cur.append(ring[i])
    if len(cur) >= 2:
        chunks.append(cur)
    return chunks


def _unwrap_ring_for_fill(ring: list[tuple[float, float]]) -> list[list[tuple[float, float]]]:
    """Handle antimeridian-crossing polygon rings cleanly when filling the land mask."""
    if not any(abs(ring[i][0] - ring[i - 1][0]) > 180.0 for i in range(1, len(ring))):
        return [ring]
    # Unwrap longitudes continuously, then render shifted by -360, 0, +360.
    unwrapped = [ring[0]]
    for i in range(1, len(ring)):
        lon, lat = ring[i]
        prev_lon = unwrapped[-1][0]
        while lon - prev_lon > 180.0:
            lon -= 360.0
        while lon - prev_lon < -180.0:
            lon += 360.0
        unwrapped.append((lon, lat))
    variants = []
    for shift in (-360.0, 0.0, 360.0):
        shifted = [(lon + shift, lat) for lon, lat in unwrapped]
        xs = [p[0] for p in shifted]
        if max(xs) >= -180.0 and min(xs) <= 180.0:
            variants.append(shifted)
    return variants


def bake(topo_path: Path, bathy_path: Path, night_path: Path) -> dict:
    import cv2
    import numpy as np
    from PIL import Image

    topo = json.loads(topo_path.read_text(encoding="utf-8"))
    decoded_arcs = _decode_arcs(topo)
    arc_count = len(decoded_arcs)
    vertex_count = sum(len(a) for a in decoded_arcs)
    assert vertex_count > MIN_VERTICES, f"Insufficient coastline vertices: {vertex_count} <= {MIN_VERTICES}"

    # 1. Exact 50m land polygon mask (uint8 0=ocean, 255=land)
    land_mask = np.zeros((HEIGHT, WIDTH), dtype=np.uint8)
    land_obj = topo["objects"]["land"]
    for geom in land_obj["geometries"]:
        gtype = geom["type"]
        polys = [geom["arcs"]] if gtype == "Polygon" else (geom["arcs"] if gtype == "MultiPolygon" else [])
        for poly in polys:
            if not poly:
                continue
            outer_ring = _stitch_ring(poly[0], decoded_arcs)
            if len(outer_ring) < 3:
                continue
            for variant in _unwrap_ring_for_fill(outer_ring):
                pts = np.array([[_lonlat_to_px(lon, lat) for lon, lat in variant]], dtype=np.int32)
                cv2.fillPoly(land_mask, pts, 255)
            # Punch inland seas / lakes (holes)
            for hole_arcs in poly[1:]:
                hole_ring = _stitch_ring(hole_arcs, decoded_arcs)
                if len(hole_ring) < 3:
                    continue
                for variant in _unwrap_ring_for_fill(hole_ring):
                    pts = np.array([[_lonlat_to_px(lon, lat) for lon, lat in variant]], dtype=np.int32)
                    cv2.fillPoly(land_mask, pts, 0)

    # Anti-aliased fractional land alpha for seamless coastlines
    land_f = cv2.GaussianBlur(land_mask.astype(np.float32) / 255.0, (3, 3), 0.65)
    land_f3 = land_f[..., None]

    # 2. Load 4096x2048 topography/bathymetry base for real mountain relief & ocean trench depth
    bathy_im = Image.open(bathy_path).convert("RGB")
    if bathy_im.size != (WIDTH, HEIGHT):
        bathy_im = bathy_im.resize((WIDTH, HEIGHT), Image.Resampling.LANCZOS)
    bathy = np.asarray(bathy_im, dtype=np.float32) / 255.0
    bathy_luma = 0.299 * bathy[..., 0] + 0.587 * bathy[..., 1] + 0.114 * bathy[..., 2]
    # Normalize terrain relief softly so mountain ranges (Himalayas, Andes, Alps, Rockies) read crisply in dark graphite
    relief_high = cv2.GaussianBlur(bathy_luma, (0, 0), 1.1)
    relief_norm = np.clip((relief_high - 0.14) / 0.62, 0.0, 1.0)
    # Subtle ocean depth variation (0=deep abyssal trench, 1=mid-ocean ridge / continental shelf)
    shelf = np.clip((bathy_luma - 0.05) / 0.36, 0.0, 1.0)

    # 3. Load 4096x2048 NASA Earth-at-Night city lights and strictly mask to land (zero ocean noise!)
    night_im = Image.open(night_path).convert("RGB")
    if night_im.size != (WIDTH, HEIGHT):
        night_im = night_im.resize((WIDTH, HEIGHT), Image.Resampling.LANCZOS)
    night_raw = np.asarray(night_im, dtype=np.float32) / 255.0
    # Suppress blue ocean background baked into earth-night.jpg; extract warm/bright urban clusters
    warm_luma = np.clip(0.58 * night_raw[..., 0] + 0.40 * night_raw[..., 1] - 0.08 * night_raw[..., 2], 0.0, 1.0)
    # Allow 1-2px coastal spill so port cities (Tokyo/NYC/Shanghai/Dubai) glow right along the shore
    coastal_mask = cv2.dilate(land_mask, np.ones((3, 3), dtype=np.uint8), iterations=1).astype(np.float32) / 255.0
    coastal_mask = cv2.GaussianBlur(coastal_mask, (5, 5), 1.0)
    # Boost bright city cores with punchier gamma for 3m living-room TV legibility & suppress dim floor
    urban_core = np.clip((warm_luma - 0.08) / 0.86, 0.0, 1.0) ** 0.62
    urban_core *= coastal_mask
    urban_halo = cv2.GaussianBlur(urban_core, (0, 0), 3.6) * 0.68
    urban_energy = np.clip(urban_core * 1.48 + urban_halo, 0.0, 1.0)

    # Build pure night-lights emission map (warm amber-gold cities with crisp ivory-gold cores)
    night_rgb = np.zeros((HEIGHT, WIDTH, 3), dtype=np.float32)
    night_rgb[..., 0] = np.clip(urban_energy * 1.25, 0.0, 1.0)          # R (warm gold)
    night_rgb[..., 1] = np.clip((urban_energy ** 1.04) * 0.90, 0.0, 1.0) # G (amber)
    night_rgb[..., 2] = np.clip((urban_energy ** 1.45) * 0.46, 0.0, 1.0) # B (crisp white-gold core)

    # 4. Compose tactical dark diffuse base (RGB float32)
    # Ocean: deep abyssal charcoal-navy (#04070E -> #0E1F34 along continental shelves & ridges)
    ocean_deep = np.array([0.015, 0.026, 0.052], dtype=np.float32)
    ocean_shelf = np.array([0.055, 0.118, 0.205], dtype=np.float32)
    ocean_rgb = ocean_deep + (ocean_shelf - ocean_deep) * (shelf[..., None] ** 1.32)

    # Land: rich dark graphite slate with legible topographic relief (#121924 -> #2C394E)
    land_low = np.array([0.072, 0.098, 0.140], dtype=np.float32)
    land_high = np.array([0.215, 0.275, 0.360], dtype=np.float32)
    land_rgb = land_low + (land_high - land_low) * (relief_norm[..., None] ** 0.85)

    diffuse = ocean_rgb * (1.0 - land_f3) + land_rgb * land_f3
    # Bake warm urban gold glow into diffuse so twilight & lit sides display civilization density cleanly
    diffuse = np.clip(diffuse + night_rgb * 0.62, 0.0, 1.0)

    # Convert to uint8 BGR for crisp anti-aliased OpenCV vector strokes
    diffuse_bgr = (diffuse[..., ::-1] * 255.0).astype(np.uint8).copy()
    night_bgr = (night_rgb[..., ::-1] * 255.0).astype(np.uint8).copy()

    # 5. Subtle 15 deg tactical lat/lon graticule (ultra-restrained, primarily over ocean)
    grid_overlay = np.zeros_like(diffuse_bgr, dtype=np.uint8)
    grid_color = (128, 92, 42)  # muted cold-cyan BGR
    for lon in range(-180, 180, 15):
        x = int(round(_lonlat_to_px(float(lon), 0.0)[0]))
        thick = 1
        cv2.line(grid_overlay, (x, 0), (x, HEIGHT - 1), grid_color, thick, cv2.LINE_AA)
    for lat in range(-75, 90, 15):
        y = int(round(_lonlat_to_px(0.0, float(lat))[1]))
        c = (165, 130, 56) if lat == 0 else grid_color
        cv2.line(grid_overlay, (0, y), (WIDTH - 1, y), c, 1, cv2.LINE_AA)
    grid_alpha = np.where(land_mask > 0, 0.06, 0.17)[..., None].astype(np.float32)
    diffuse_bgr = np.clip(diffuse_bgr.astype(np.float32) + grid_overlay.astype(np.float32) * grid_alpha, 0, 255).astype(np.uint8)

    # 6. Draw sub-pixel crisp country borders (all 241 countries from 50m TopoJSON)
    border_layer = np.zeros_like(diffuse_bgr, dtype=np.uint8)
    for geom in topo["objects"]["countries"]["geometries"]:
        gtype = geom["type"]
        polys = [geom["arcs"]] if gtype == "Polygon" else (geom["arcs"] if gtype == "MultiPolygon" else [])
        for poly in polys:
            for ring_idx in poly:
                ring = _stitch_ring(ring_idx, decoded_arcs)
                for seg in _split_antimeridian_segments(ring):
                    pts = np.array([_lonlat_to_px(lon, lat) for lon, lat in seg], dtype=np.int32).reshape((-1, 1, 2))
                    cv2.polylines(border_layer, [pts], False, (108, 92, 54), 1, cv2.LINE_AA)
    diffuse_bgr = np.clip(diffuse_bgr.astype(np.float32) + border_layer.astype(np.float32) * 0.42, 0, 255).astype(np.uint8)

    # 7. Draw crisp high-precision 50m coastline stroke (dark teal-cyan edge, skipping synthetic +/-84.5 deg south pole closing edge)
    coast_layer = np.zeros_like(diffuse_bgr, dtype=np.uint8)
    for geom in land_obj["geometries"]:
        gtype = geom["type"]
        polys = [geom["arcs"]] if gtype == "Polygon" else (geom["arcs"] if gtype == "MultiPolygon" else [])
        for poly in polys:
            for ring_idx in poly:
                ring = _stitch_ring(ring_idx, decoded_arcs)
                for seg in _split_antimeridian_segments(ring):
                    # Filter out artificial South Pole frame-edge segments around -85..-90 deg
                    sub = []
                    for lon, lat in seg:
                        if lat < -84.2:
                            if len(sub) >= 2:
                                pts = np.array([_lonlat_to_px(a, b) for a, b in sub], dtype=np.int32).reshape((-1, 1, 2))
                                cv2.polylines(coast_layer, [pts], False, (158, 126, 48), 2, cv2.LINE_AA)
                            sub = []
                        else:
                            sub.append((lon, lat))
                    if len(sub) >= 2:
                        pts = np.array([_lonlat_to_px(a, b) for a, b in sub], dtype=np.int32).reshape((-1, 1, 2))
                        cv2.polylines(coast_layer, [pts], False, (158, 126, 48), 2, cv2.LINE_AA)
    coast_soft = cv2.GaussianBlur(coast_layer, (0, 0), 1.4)
    diffuse_bgr = np.clip(
        diffuse_bgr.astype(np.float32) + coast_layer.astype(np.float32) * 0.48 + coast_soft.astype(np.float32) * 0.18,
        0,
        255,
    ).astype(np.uint8)
    # Give night emission map a razor-thin dark-cyan coastal whisper so continents read cleanly on the night side
    night_bgr = np.clip(night_bgr.astype(np.float32) + coast_layer.astype(np.float32) * 0.18, 0, 255).astype(np.uint8)

    # 8. Land/sea specular separation mask (ocean subtle cool sheen, land matte dark)
    spec_val = np.where(land_mask > 0, 24, 178).astype(np.uint8)
    spec_val = cv2.GaussianBlur(spec_val, (3, 3), 0.7)
    # Add subtle ocean shelf specular nuance
    spec_bgr = np.stack([
        np.clip(spec_val.astype(np.float32) * (0.95 + 0.15 * shelf), 0, 255),
        np.clip(spec_val.astype(np.float32) * (0.86 + 0.10 * shelf), 0, 255),
        np.clip(spec_val.astype(np.float32) * (0.72 + 0.08 * shelf), 0, 255),
    ], axis=-1).astype(np.uint8)

    RESOURCES_DIR.mkdir(parents=True, exist_ok=True)
    outputs = [
        ("earth_diffuse_night_4k.jpg", diffuse_bgr, 90),
        ("earth_specular_4k.jpg", spec_bgr, 86),
        ("earth_night_lights_4k.jpg", night_bgr, 88),
    ]
    manifest_files = {}
    total_bytes = 0
    for fname, arr_bgr, q in outputs:
        out_path = RESOURCES_DIR / fname
        rgb = arr_bgr[..., ::-1]
        Image.fromarray(rgb).save(out_path, format="JPEG", quality=q, optimize=True, progressive=False)
        raw = out_path.read_bytes()
        total_bytes += len(raw)
        manifest_files[fname] = {
            "width": WIDTH,
            "height": HEIGHT,
            "bytes": len(raw),
            "sha256": hashlib.sha256(raw).hexdigest(),
        }

    manifest = {
        "source_topojson": topo_path.name,
        "arc_count": arc_count,
        "vertex_count": vertex_count,
        "country_count": len(topo["objects"]["countries"]["geometries"]),
        "total_bytes": total_bytes,
        "files": manifest_files,
    }
    META_PATH.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    return manifest


def verify() -> dict:
    from PIL import Image

    assert META_PATH.is_file(), f"Missing manifest: {META_PATH}"
    manifest = json.loads(META_PATH.read_text(encoding="utf-8"))
    assert manifest["vertex_count"] > MIN_VERTICES, f"vertex_count too low: {manifest['vertex_count']}"
    for fname in ("earth_diffuse_night_4k.jpg", "earth_specular_4k.jpg", "earth_night_lights_4k.jpg"):
        path = RESOURCES_DIR / fname
        assert path.is_file(), f"Missing texture: {path}"
        with Image.open(path) as im:
            assert im.size == (WIDTH, HEIGHT), f"Wrong size for {fname}: {im.size}"
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        assert digest == manifest["files"][fname]["sha256"], f"SHA mismatch for {fname}"
    return manifest


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--bake", action="store_true")
    ap.add_argument("--verify", action="store_true")
    ap.add_argument("--topo", type=Path, default=DEFAULT_TOPO)
    ap.add_argument("--bathy", type=Path, default=DEFAULT_TOPO_BATHY)
    ap.add_argument("--night-lights", type=Path, default=DEFAULT_NIGHT_LIGHTS)
    args = ap.parse_args()
    if args.bake:
        m = bake(args.topo, args.bathy, args.night_lights)
        print(json.dumps(m, indent=2))
    if args.verify or not args.bake:
        m = verify()
        print(f"EARTH_4K_VERIFIED vertices={m['vertex_count']} arcs={m['arc_count']} total_bytes={m['total_bytes']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
