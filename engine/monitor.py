#!/usr/bin/env python3
"""
FlightRunner Engine — Multi-mode (Explore N-day lowest + Fixed-date + Same-Date Bargains) round-trip & multi-origin price monitor.

Data sources:
  - Explore (next N days lowest): Ctrip fuzzySearch (round-trip tt=2 with stay-range sr, or one-way tt=1)
    -> CSAir minPrice (domestic one-way fallback) -> FlyAI CLI fallback.
  - Fixed-date tracking: Fliggy FlyAI CLI (@fly-ai/flyai-cli, supports round-trip --back-date,
    --transport-no & --journey-type) -> Ctrip fuzzySearch exact-date round-trip/one-way fallback.

Storage:
  - ~/.flight-widget/config.json
  - ~/.flight-widget/flight.db   (SQLite WAL history for 7d/30d trends, sparklines & alert dedup)
  - ~/.flight-widget/latest.json (Atomic snapshot read by the macOS SwiftUI desktop card)
  - ~/.flight-widget/.fetch.lock (Cross-process flock preventing concurrent fetch races)
"""
from __future__ import annotations

import argparse
import base64
from concurrent.futures import ThreadPoolExecutor, as_completed
import contextlib
import fcntl
import json
import math
import os
import random
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.request
from datetime import date, datetime, timedelta
from pathlib import Path
from typing import Any, Dict, Iterator, List, Optional, Tuple

PROJECT_DIR = Path(__file__).resolve().parent.parent
AIRPORTS_PATH = Path(__file__).resolve().parent / "airports.json"
DATA_DIR = Path(
    os.environ.get("FLIGHT_RUNNER_HOME")
    or os.environ.get("FLIGHT_WIDGET_HOME")
    or str(Path.home() / ".flight-widget")
)
CONFIG_PATH = DATA_DIR / "config.json"
CUSTOM_CITIES_PATH = DATA_DIR / "custom_cities.json"
DB_PATH = DATA_DIR / "flight.db"
LATEST_PATH = DATA_DIR / "latest.json"
LOCK_PATH = DATA_DIR / ".fetch.lock"
LOG_DIR = DATA_DIR / "logs"

UA = (
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
    "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
)

GREATER_CHINA_EXTRA_CODES = {
    "HKG", "MFM", "TPE", "KHH", "RMQ", "TSA", "TNN", "HUN", "MZG", "KNH",
}


def _source_provider(source: str) -> str:
    """Map concrete data source identifiers into canonical provider ledgers for anti-jitter stats."""
    s = (source or "").strip().lower()
    if not s:
        return ""
    if s.startswith("flyai"):
        return "flyai"
    if s.startswith("google"):
        return "google"
    if s == "ctrip_ow_pair" or s.startswith("ctrip_fuzzy_ow_pair"):
        return "ctrip_ow_pair"
    if s.startswith("ctrip"):
        return "ctrip"
    if s.startswith("csair"):
        return "csair"
    return s.split("_")[0]


def _provider_label(provider_or_source: str) -> str:
    p = _source_provider(provider_or_source)
    return {
        "flyai": "飞猪",
        "google": "Google",
        "ctrip": "携程",
        "ctrip_ow_pair": "携程单程拼价",
        "csair": "南航",
    }.get(p, p or "其他")


def _detect_https_proxy() -> str:
    """Detect active HTTPS proxy from environment or macOS System Configuration."""
    for k in ("HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"):
        v = (os.environ.get(k) or "").strip()
        if v:
            return v
    try:
        proxies = urllib.request.getproxies() or {}
        for k in ("https", "http"):
            v = (proxies.get(k) or "").strip()
            if v:
                return v
    except Exception:
        pass
    return ""


# ---------------------------------------------------------------------------
# Cross-process File Lock
# ---------------------------------------------------------------------------
@contextlib.contextmanager
def fetch_lock(timeout_sec: float = 90.0) -> Iterator[None]:
    """Serialize fetch runs across launchd, in-app scheduler, and manual CLI invocations."""
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    fd = os.open(str(LOCK_PATH), os.O_CREAT | os.O_RDWR, 0o600)
    deadline = time.monotonic() + timeout_sec
    acquired = False
    try:
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                acquired = True
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise TimeoutError("Timed out waiting for another flight fetch to finish")
                time.sleep(0.5)
        yield
    finally:
        if acquired:
            try:
                fcntl.flock(fd, fcntl.LOCK_UN)
            except OSError:
                pass
        os.close(fd)


# ---------------------------------------------------------------------------
# Airport & City Catalog (bundled airports.json + dynamic custom_cities.json)
# ---------------------------------------------------------------------------
def load_airports() -> List[Dict[str, Any]]:
    with open(AIRPORTS_PATH, "r", encoding="utf-8") as f:
        base: List[Dict[str, Any]] = json.load(f)
    seen = {str(a.get("code") or "").upper() for a in base}
    if CUSTOM_CITIES_PATH.exists():
        try:
            with open(CUSTOM_CITIES_PATH, "r", encoding="utf-8") as f:
                custom = json.load(f)
            if isinstance(custom, list):
                for item in custom:
                    if not isinstance(item, dict):
                        continue
                    code = str(item.get("code") or "").strip().upper()
                    if not re.fullmatch(r"[A-Z]{3}", code) or code in seen:
                        continue
                    seen.add(code)
                    base.append(item)
        except Exception:
            pass
    return base


AIRPORTS: List[Dict[str, Any]] = []
BY_CODE: Dict[str, Dict[str, Any]] = {}
BY_NAME: Dict[str, Dict[str, Any]] = {}
BY_ALIAS: Dict[str, Dict[str, Any]] = {}
BY_PINYIN: Dict[str, Dict[str, Any]] = {}


def _index_airport_record(a: Dict[str, Any]) -> None:
    code = str(a.get("code") or "").strip().upper()
    city_code = str(a.get("city_code") or code).strip().upper()
    if not code:
        return
    BY_CODE[code] = a
    if city_code not in BY_CODE or code == city_code:
        BY_CODE[city_code] = a
    name = str(a.get("name") or "").strip()
    if name:
        existing = BY_NAME.get(name)
        if existing is None or (code == city_code):
            BY_NAME[name] = a
    py = str(a.get("pinyin") or "").strip().lower()
    if py and (py not in BY_PINYIN or code == city_code):
        BY_PINYIN[py] = a
    for al in (a.get("aliases") or []):
        alk = str(al).strip().lower()
        if alk and (alk not in BY_ALIAS or code == city_code):
            BY_ALIAS[alk] = a


def _rebuild_airport_indexes() -> None:
    global AIRPORTS
    AIRPORTS = load_airports()
    BY_CODE.clear()
    BY_NAME.clear()
    BY_ALIAS.clear()
    BY_PINYIN.clear()
    for _a in AIRPORTS:
        _index_airport_record(_a)


_rebuild_airport_indexes()


def _is_iata_code(value: str) -> bool:
    return bool(re.fullmatch(r"[A-Z]{3}", (value or "").strip().upper()))


def _clean_ctrip_city_name(raw_name: str, code: str, country: str = "") -> str:
    up = (code or "").strip().upper()
    if up in BY_CODE:
        return str(BY_CODE[up].get("name") or raw_name)
    name = (raw_name or up).strip()
    if name.startswith("中国") and len(name) >= 4:
        name = name[2:]
    # Strip trailing parenthetical country suffix like "伦敦(英国)" -> "伦敦"
    m = re.match(r"^(.+?)[(（]([^)）]+)[)）]$", name)
    if m and country and (m.group(2) in country or country in m.group(2)):
        name = m.group(1).strip()
    return name or up


def register_custom_city(record: Dict[str, Any]) -> None:
    """Persist an online-resolved city to ~/.flight-widget/custom_cities.json for Swift + Python sharing."""
    code = str(record.get("code") or "").strip().upper()
    city_code = str(record.get("city_code") or code).strip().upper()
    if not _is_iata_code(code) or not _is_iata_code(city_code):
        return
    if code in BY_CODE and city_code in BY_CODE:
        return
    norm_rec = {
        "code": code,
        "city_code": city_code,
        "name": str(record.get("name") or city_code).strip(),
        "en": str(record.get("en") or "").strip(),
        "airport": str(record.get("airport") or "").strip(),
        "lat": float(record.get("lat") or 0.0),
        "lon": float(record.get("lon") or 0.0),
        "domestic": bool(record.get("domestic", False)),
        "hub": bool(record.get("hub", False)),
        "country": str(record.get("country") or "").strip(),
        "country_code": str(record.get("country_code") or "").strip().upper(),
        "pinyin": str(record.get("pinyin") or "").strip().lower(),
        "short_pinyin": str(record.get("short_pinyin") or "").strip().lower(),
    }
    if record.get("aliases"):
        norm_rec["aliases"] = list(record["aliases"])

    AIRPORTS.append(norm_rec)
    _index_airport_record(norm_rec)

    existing_custom: List[Dict[str, Any]] = []
    if CUSTOM_CITIES_PATH.exists():
        try:
            with open(CUSTOM_CITIES_PATH, "r", encoding="utf-8") as f:
                loaded = json.load(f)
            if isinstance(loaded, list):
                existing_custom = [x for x in loaded if isinstance(x, dict)]
        except Exception:
            existing_custom = []
    if not any(str(x.get("code") or "").upper() == code for x in existing_custom):
        existing_custom.append(norm_rec)
        try:
            atomic_write_json(CUSTOM_CITIES_PATH, existing_custom)
        except Exception:
            pass


def search_online_cities(query: str, limit: int = 8) -> List[Dict[str, Any]]:
    """Query Ctrip international flight POI autocomplete (with Qunar fallback) for global city lookup."""
    q = (query or "").strip()
    if not q:
        return []
    import urllib.parse

    results: List[Dict[str, Any]] = []
    seen_codes: set[str] = set()
    hmt_codes = {"HKG", "MFM", "TPE", "KHH", "RMQ", "TSA", "TNN", "HUN", "MZG", "KNH"}

    def _add_ctrip_city(node: Dict[str, Any], matched_airport: str = "") -> None:
        code = str(node.get("Code") or "").strip().upper()
        if not _is_iata_code(code) or code in seen_codes:
            return
        cc = str(node.get("CountryCode") or "").strip().upper()
        country = str(node.get("Country") or "").strip()
        prov = str(node.get("Province") or "").strip()
        if code == "HKG" or prov == "香港":
            country, cc, dom = "中国香港", "HK", False
        elif code == "MFM" or prov == "澳门":
            country, cc, dom = "中国澳门", "MO", False
        elif code in hmt_codes or prov == "台湾":
            country, cc, dom = "中国台湾", "TW", False
        else:
            dom = (cc == "CN")
        raw_name = str(node.get("Name") or node.get("CityName") or code)
        name = _clean_ctrip_city_name(raw_name, code, country)
        airport_name = matched_airport
        if not airport_name:
            for sub in (node.get("Datas") or []):
                if isinstance(sub, dict) and sub.get("Type") == 3 and _is_iata_code(str(sub.get("Code") or "")):
                    airport_name = str(sub.get("Name") or "")
                    break
        seen_codes.add(code)
        results.append(
            {
                "code": code,
                "city_code": code,
                "name": name,
                "en": str(node.get("EName") or "").strip(),
                "airport": airport_name,
                "lat": 0.0,
                "lon": 0.0,
                "domestic": dom,
                "hub": False,
                "country": country,
                "country_code": cc,
                "pinyin": str(node.get("Spell") or "").strip().lower(),
                "short_pinyin": str(node.get("ShortSpell") or "").strip().lower(),
            }
        )

    url = "https://flights.ctrip.com/international/search/api/poi/search?key=" + urllib.parse.quote(q)
    data = curl_json(
        url,
        method="GET",
        headers={
            "Referer": "https://flights.ctrip.com/",
            "Accept": "application/json, text/plain, */*",
        },
        timeout=6,
    )
    if isinstance(data, dict):
        for item in data.get("Data") or []:
            if not isinstance(item, dict):
                continue
            t = item.get("Type")
            if t in (5, 4):
                _add_ctrip_city(item)
            elif t == 1:
                for sub in (item.get("Datas") or []):
                    if isinstance(sub, dict) and sub.get("Type") in (5, 4):
                        _add_ctrip_city(sub)
            elif t == 3:
                ap_name = str(item.get("Name") or "").strip()
                ap_code = str(item.get("Code") or "").strip().upper()
                ap_label = f"{ap_name} ({ap_code})" if ap_name and _is_iata_code(ap_code) else ap_name
                parent_added = False
                for sub in (item.get("Datas") or []):
                    if isinstance(sub, dict) and sub.get("Type") in (5, 4):
                        _add_ctrip_city(sub, matched_airport=ap_label)
                        parent_added = True
                if not parent_added and _is_iata_code(ap_code):
                    pseudo = dict(item)
                    pseudo["Name"] = item.get("CityName") or item.get("Name") or ap_code
                    _add_ctrip_city(pseudo, matched_airport=ap_name)
            if len(results) >= limit:
                break

    if not results:
        qurl = "https://www.qunar.com/suggest/livesearch2.jsp?q=" + urllib.parse.quote(q)
        qdata = curl_json(qurl, method="GET", headers={"Referer": "https://flight.qunar.com/"}, timeout=5)
        if isinstance(qdata, dict):
            for item in qdata.get("result") or []:
                if not isinstance(item, dict):
                    continue
                code = str(item.get("code") or "").strip().upper()
                if not _is_iata_code(code) or code in seen_codes:
                    continue
                country = str(item.get("country") or "").strip()
                name = _clean_ctrip_city_name(str(item.get("key") or code), code, country)
                seen_codes.add(code)
                results.append(
                    {
                        "code": code,
                        "city_code": code,
                        "name": name,
                        "en": "",
                        "airport": str(item.get("airport") or "").strip(),
                        "lat": 0.0,
                        "lon": 0.0,
                        "domestic": (country == "中国" and code not in hmt_codes),
                        "hub": False,
                        "country": country,
                        "country_code": "CN" if country == "中国" else "",
                        "pinyin": "",
                        "short_pinyin": "",
                    }
                )
                if len(results) >= limit:
                    break

    return results[:limit]


def normalize_city(code_or_name: str) -> Tuple[str, str, bool]:
    """Resolve IATA code or Chinese/English city name/alias/pinyin -> (city_code, cn_name, is_domestic)."""
    raw = (code_or_name or "").strip()
    if not raw:
        return "SZX", "深圳", True
    up = raw.upper()
    if up in BY_CODE:
        a = BY_CODE[up]
        return a["city_code"], a["name"], bool(a.get("domestic", False))
    if raw in BY_NAME:
        a = BY_NAME[raw]
        return a["city_code"], a["name"], bool(a.get("domestic", False))
    low = raw.lower()
    if low in BY_ALIAS:
        a = BY_ALIAS[low]
        return a["city_code"], a["name"], bool(a.get("domestic", False))
    compact = re.sub(r"[\s'\-]+", "", low)
    if compact in BY_PINYIN:
        a = BY_PINYIN[compact]
        return a["city_code"], a["name"], bool(a.get("domestic", False))
    for a in AIRPORTS:
        if a.get("en", "").lower() == low:
            return a["city_code"], a["name"], bool(a.get("domestic", False))
    return up, raw, False


def resolve_city_with_online(code_or_name: str) -> Tuple[str, str, bool]:
    """Resolve city from local catalog; if unresolved non-IATA text, fallback to online POI search & cache."""
    raw = (code_or_name or "").strip()
    code, name, dom = normalize_city(raw)
    if code in BY_CODE:
        return code, name, dom
    if _is_iata_code(raw):
        hits = search_online_cities(raw.upper(), limit=1)
        if hits and hits[0]["code"] == raw.upper():
            register_custom_city(hits[0])
            return hits[0]["city_code"], hits[0]["name"], bool(hits[0]["domestic"])
        return code, name, dom
    hits = search_online_cities(raw, limit=3)
    if hits:
        best = hits[0]
        register_custom_city(best)
        return best["city_code"], best["name"], bool(best["domestic"])
    return code, name, dom


def haversine_km(lat1: float, lon1: float, lat2: float, lon2: float) -> float:
    r = 6371.0
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp = math.radians(lat2 - lat1)
    dl = math.radians(lon2 - lon1)
    a = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2 * r * math.asin(min(1.0, math.sqrt(a)))


def resolve_coords(lat: float, lon: float, country_code: str = "") -> Dict[str, Any]:
    """Find nearest airport & normalize to city code (respecting CN mainland border & hub priority)."""
    cc = (country_code or "").strip().upper()
    geo_airports = [a for a in AIRPORTS if float(a.get("lat") or 0.0) != 0.0 or float(a.get("lon") or 0.0) != 0.0]
    candidates = geo_airports or AIRPORTS
    if cc == "CN":
        dom_only = [a for a in candidates if a.get("domestic")]
        if dom_only:
            candidates = dom_only
    scored = []
    for a in candidates:
        d = haversine_km(lat, lon, float(a["lat"]), float(a["lon"]))
        scored.append((d, a))
    scored.sort(key=lambda x: x[0])
    nearest_dist, nearest = scored[0]
    chosen = nearest
    chosen_dist = nearest_dist
    if not nearest.get("hub"):
        for d, a in scored[:6]:
            if a.get("hub") and d <= 65.0 and (d - nearest_dist) <= 35.0:
                chosen = a
                chosen_dist = d
                break
    return {
        "airport_code": chosen["code"],
        "city_code": chosen["city_code"],
        "name": chosen["name"],
        "airport": chosen["airport"],
        "domestic": bool(chosen.get("domestic", False)),
        "distance_km": round(chosen_dist, 1),
    }


def curl_json(
    url: str,
    method: str = "GET",
    payload: Optional[Dict[str, Any]] = None,
    headers: Optional[Dict[str, str]] = None,
    timeout: int = 18,
) -> Optional[Any]:
    """Execute HTTP request via macOS system curl (uses Keychain Root CAs cleanly)."""
    cmd = ["/usr/bin/curl", "-sS", "-m", str(timeout), "-X", method, url]
    hdrs = {"User-Agent": UA}
    if headers:
        hdrs.update(headers)
    for k, v in hdrs.items():
        cmd += ["-H", f"{k}: {v}"]
    if payload is not None:
        cmd += ["-H", "Content-Type: application/json", "-d", json.dumps(payload, ensure_ascii=False)]
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout + 5)
        if proc.returncode != 0 or not proc.stdout.strip():
            return None
        return json.loads(proc.stdout)
    except Exception:
        return None


def curl_text(
    url: str,
    headers: Optional[Dict[str, str]] = None,
    timeout: int = 20,
    prefer_system_proxy: bool = False,
    retries: int = 2,
) -> Optional[str]:
    """Fetch HTML/text via macOS system curl with optional macOS system proxy awareness & polite retry."""
    proxy = _detect_https_proxy() if prefer_system_proxy else ""
    attempts: List[str] = []
    if proxy:
        attempts.append(proxy)
    attempts.append("")
    if retries > 1 and len(attempts) < retries:
        attempts.append(proxy)

    hdrs = {"User-Agent": UA}
    if headers:
        hdrs.update(headers)

    tried = 0
    for px in attempts[: max(1, retries)]:
        if tried > 0:
            time.sleep(random.uniform(0.9, 1.7))
        tried += 1
        cmd = ["/usr/bin/curl", "-sSL", "-m", str(timeout), "-w", "\n__HTTP_CODE__:%{http_code}"]
        if px:
            cmd += ["-x", px]
        for k, v in hdrs.items():
            cmd += ["-H", f"{k}: {v}"]
        cmd.append(url)
        try:
            proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout + 6)
            if proc.returncode != 0 or not proc.stdout:
                continue
            out = proc.stdout
            marker = "\n__HTTP_CODE__:"
            idx = out.rfind(marker)
            if idx != -1:
                code_str = out[idx + len(marker) :].strip()
                body = out[:idx]
                if code_str == "200" and len(body) > 1000:
                    return body
                continue
            if len(out) > 1000:
                return out
        except Exception:
            continue
    return None


def _is_greater_china(city_code: str) -> bool:
    code, _, dom = normalize_city(city_code)
    return bool(dom or code.upper() in GREATER_CHINA_EXTRA_CODES)


def _is_domestic_cn_route(origin_code: str, dest_code: str) -> bool:
    _, _, o_dom = normalize_city(origin_code)
    _, _, d_dom = normalize_city(dest_code)
    return bool(o_dom and d_dom)


def _is_overseas_route(origin_code: str, dest_code: str) -> bool:
    """True when neither origin nor destination is in Greater China (CN/HK/MO/TW)."""
    return (not _is_greater_china(origin_code)) and (not _is_greater_china(dest_code))


def resolve_ip_origin() -> Optional[Dict[str, Any]]:
    """Fallback IP geolocation (used only when CoreLocation is unavailable)."""
    data = curl_json("http://ip-api.com/json/?lang=zh-CN", timeout=8)
    if isinstance(data, dict) and data.get("status") == "success" and "lat" in data and "lon" in data:
        res = resolve_coords(float(data["lat"]), float(data["lon"]))
        res["source"] = "ip"
        res["ip_city"] = data.get("city", "")
        return res
    data2 = curl_json("https://ipinfo.io/json", timeout=8)
    if isinstance(data2, dict) and data2.get("loc"):
        try:
            lat_s, lon_s = data2["loc"].split(",")
            res = resolve_coords(float(lat_s), float(lon_s))
            res["source"] = "ip"
            res["ip_city"] = data2.get("city", "")
            return res
        except Exception:
            pass
    return None


# ---------------------------------------------------------------------------
# Config Management (Multi-Origin & Round-Trip Native)
# ---------------------------------------------------------------------------
def default_config() -> Dict[str, Any]:
    today = date.today()
    d1 = (today + timedelta(days=18)).isoformat()
    r1 = (today + timedelta(days=22)).isoformat()
    d2 = (today + timedelta(days=19)).isoformat()
    r2 = (today + timedelta(days=23)).isoformat()
    return {
        "origin_mode": "auto",  # "auto" (CoreLocation + extra_origins) or "manual" (manual_origins)
        "manual_origin": "SZX",
        "manual_origins": ["SZX", "HKG"],
        "extra_origins": ["HKG"],
        "fallback_origin": "SZX",
        "resolved_origin": "SZX",
        "resolved_origin_name": "深圳",
        "resolved_origin_source": "fallback",  # "corelocation" | "ip" | "manual" | "fallback"
        "resolved_at": "",
        "explore": {
            "window_days": 30,
            "trip_type": "roundtrip",  # "roundtrip" | "oneway"
            "stay_min_days": 3,
            "stay_max_days": 7,
            "interval_hours": 4.0,
            "destinations": [
                {"code": "TYO", "name": "东京", "threshold": 2200},
                {"code": "SEL", "name": "首尔", "threshold": 1400},
                {"code": "MNL", "name": "马尼拉", "threshold": 1500},
            ],
        },
        "fixed": {
            "interval_hours": 1.5,
            "default_trip_type": "roundtrip",
            "default_stay_days": 4,
            "max_duration_min": 0,  # 0 = smart adaptive anti-detour, -1 = unlimited, >0 = cap in minutes
            "routes": [
                {
                    "to": "TYO",
                    "to_name": "东京",
                    "date": d1,
                    "return_date": r1,
                    "trip_type": "roundtrip",
                    "cabin": "economy",
                    "direct_only": False,
                    "focus_flight": "",
                    "threshold": 2500,
                },
                {
                    "to": "SEL",
                    "to_name": "首尔",
                    "date": d1,
                    "return_date": r1,
                    "trip_type": "roundtrip",
                    "cabin": "economy",
                    "direct_only": False,
                    "focus_flight": "",
                    "threshold": 1600,
                },
                {
                    "to": "MNL",
                    "to_name": "马尼拉",
                    "date": d2,
                    "return_date": r2,
                    "trip_type": "roundtrip",
                    "cabin": "economy",
                    "direct_only": False,
                    "focus_flight": "",
                    "threshold": 1800,
                },
            ],
        },
        "notifications": {
            "enabled": True,
            "cooldown_hours": 12,
        },
        "bargains": {
            "enabled": True,
            "scope": "intl",  # "intl" (境外/港澳台) | "all" (国内+境外) | "domestic" (仅国内)
            "max_items": 3,
            "max_price_intl": 1600,
            "max_price_domestic": 650,
            "min_discount_pct": 20.0,
            "verify_flyai": False,
            "max_duration_min": 720,
            "exclude_cities": [],
        },
    }


def atomic_write_json(path: Path, data: Any) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=".tmp_", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, ensure_ascii=False, indent=2)
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def load_config() -> Dict[str, Any]:
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    if not CONFIG_PATH.exists():
        cfg = default_config()
        atomic_write_json(CONFIG_PATH, cfg)
        return cfg
    with open(CONFIG_PATH, "r", encoding="utf-8") as f:
        cfg = json.load(f)

    base = default_config()
    for k, v in base.items():
        if k not in cfg:
            if k == "manual_origins":
                cfg[k] = [cfg.get("manual_origin") or "SZX"]
            elif k == "extra_origins":
                cfg[k] = []
            else:
                cfg[k] = v

    # Fill nested defaults defensively
    exp = cfg.setdefault("explore", {})
    exp.setdefault("window_days", 30)
    exp.setdefault("trip_type", "roundtrip")
    exp.setdefault("stay_min_days", 3)
    exp.setdefault("stay_max_days", 7)
    exp.setdefault("interval_hours", 4.0)
    exp.setdefault("destinations", [])

    fix = cfg.setdefault("fixed", {})
    fix.setdefault("interval_hours", 1.5)
    fix.setdefault("default_trip_type", "roundtrip")
    fix.setdefault("default_stay_days", 4)
    fix.setdefault("max_duration_min", 0)
    fix.setdefault("routes", [])

    notif = cfg.setdefault("notifications", {})
    notif.setdefault("enabled", True)
    notif.setdefault("cooldown_hours", 12)

    barg = cfg.setdefault("bargains", {})
    barg.setdefault("enabled", True)
    barg.setdefault("scope", "intl")
    barg.setdefault("max_items", 3)
    barg.setdefault("max_price_intl", 1600)
    barg.setdefault("max_price_domestic", 650)
    barg.setdefault("min_discount_pct", 20.0)
    barg.setdefault("verify_flyai", False)
    barg.setdefault("max_duration_min", 720)
    barg.setdefault("exclude_cities", [])
    return cfg


def save_config(cfg: Dict[str, Any]) -> None:
    atomic_write_json(CONFIG_PATH, cfg)


def active_origins(cfg: Dict[str, Any]) -> List[Dict[str, Any]]:
    """
    Return ordered, deduplicated list of active origin cities:
      [{"code": "SZX", "name": "深圳", "source": "corelocation", "domestic": True}, ...]
    """
    mode = cfg.get("origin_mode", "auto")
    out: List[Dict[str, Any]] = []
    seen = set()

    def _add(raw_city: str, source: str) -> None:
        code, name, dom = normalize_city(raw_city)
        if code in seen:
            return
        seen.add(code)
        out.append({"code": code, "name": name, "source": source, "domestic": dom})

    if mode == "manual":
        raw_list = cfg.get("manual_origins") or []
        if not raw_list and cfg.get("manual_origin"):
            raw_list = [cfg["manual_origin"]]
        for c in raw_list:
            if str(c).strip():
                _add(str(c), "manual")
        if not out:
            _add(cfg.get("manual_origin") or "SZX", "manual")
    else:
        primary = cfg.get("resolved_origin") or cfg.get("fallback_origin") or "SZX"
        primary_src = cfg.get("resolved_origin_source") or "fallback"
        _add(primary, primary_src)
        for c in cfg.get("extra_origins") or []:
            if str(c).strip():
                _add(str(c), "extra")

    return out


def active_origin(cfg: Dict[str, Any]) -> Tuple[str, str, str, bool]:
    """Return primary (city_code, cn_name, source_label, is_domestic)."""
    origins = active_origins(cfg)
    first = origins[0]
    return first["code"], first["name"], first["source"], bool(first["domestic"])


# ---------------------------------------------------------------------------
# SQLite Storage & Trend Analytics
# ---------------------------------------------------------------------------
def open_db() -> sqlite3.Connection:
    DATA_DIR.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(str(DB_PATH), timeout=15.0)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode=WAL;")
    conn.execute("PRAGMA busy_timeout=15000;")
    conn.executescript(
        """
        CREATE TABLE IF NOT EXISTS snapshots (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            fetched_at TEXT NOT NULL,
            origin TEXT NOT NULL,
            mode TEXT NOT NULL,
            status TEXT NOT NULL,
            route_count INTEGER DEFAULT 0,
            error_msg TEXT DEFAULT ''
        );

        CREATE TABLE IF NOT EXISTS fare_history (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            snapshot_id INTEGER NOT NULL,
            fetched_at TEXT NOT NULL,
            mode TEXT NOT NULL,
            route_key TEXT NOT NULL,
            origin TEXT NOT NULL,
            destination TEXT NOT NULL,
            depart_date TEXT DEFAULT '',
            return_date TEXT DEFAULT '',
            price REAL,
            direct_min REAL,
            currency TEXT DEFAULT 'CNY',
            is_direct INTEGER DEFAULT 0,
            airline TEXT DEFAULT '',
            flight_no TEXT DEFAULT '',
            depart_time TEXT DEFAULT '',
            arrive_time TEXT DEFAULT '',
            duration_min INTEGER DEFAULT 0,
            focus_flight TEXT DEFAULT '',
            focus_price REAL,
            source TEXT DEFAULT '',
            jump_url TEXT DEFAULT ''
        );

        CREATE INDEX IF NOT EXISTS idx_fare_route_time
            ON fare_history(route_key, fetched_at DESC);

        CREATE TABLE IF NOT EXISTS alert_log (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            route_key TEXT NOT NULL,
            alerted_at TEXT NOT NULL,
            price REAL NOT NULL,
            threshold REAL,
            reason TEXT NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_alert_route_time
            ON alert_log(route_key, alerted_at DESC);

        CREATE TABLE IF NOT EXISTS route_cycle_baseline (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            baseline_key TEXT NOT NULL UNIQUE,
            origin TEXT NOT NULL,
            destination TEXT NOT NULL,
            trip_type TEXT NOT NULL,
            updated_at TEXT NOT NULL,
            window_count INTEGER DEFAULT 0,
            min_price REAL,
            avg_price REAL,
            median_price REAL,
            p35_price REAL,
            max_price REAL,
            samples_json TEXT DEFAULT '[]'
        );
        """
    )
    conn.commit()
    return conn


def prune_old_history(conn: sqlite3.Connection, keep_days: int = 90) -> None:
    """Keep SQLite compact by trimming samples older than keep_days."""
    cutoff = (datetime.now() - timedelta(days=keep_days)).isoformat(timespec="seconds")
    conn.execute("DELETE FROM fare_history WHERE fetched_at < ?", (cutoff,))
    conn.execute("DELETE FROM snapshots WHERE fetched_at < ?", (cutoff,))
    conn.execute("DELETE FROM alert_log WHERE alerted_at < ?", (cutoff,))
    conn.commit()


def _percentile(sorted_vals: List[float], q: float) -> Optional[float]:
    if not sorted_vals:
        return None
    if len(sorted_vals) == 1:
        return sorted_vals[0]
    pos = (len(sorted_vals) - 1) * max(0.0, min(1.0, q))
    lo = int(math.floor(pos))
    hi = int(math.ceil(pos))
    if lo == hi:
        return sorted_vals[lo]
    frac = pos - lo
    return sorted_vals[lo] * (1.0 - frac) + sorted_vals[hi] * frac


def _load_cycle_baseline_map(conn: sqlite3.Connection) -> Dict[str, Dict[str, Any]]:
    rows = conn.execute("SELECT * FROM route_cycle_baseline").fetchall()
    out: Dict[str, Dict[str, Any]] = {}
    for r in rows:
        try:
            samples = json.loads(r["samples_json"] or "[]")
        except Exception:
            samples = []
        prices = [float(s["price"]) for s in samples if isinstance(s, dict) and s.get("price")]
        out[str(r["baseline_key"])] = {
            "baseline_key": str(r["baseline_key"]),
            "origin": str(r["origin"]),
            "destination": str(r["destination"]),
            "trip_type": str(r["trip_type"]),
            "updated_at": str(r["updated_at"]),
            "window_count": int(r["window_count"] or len(prices)),
            "min_price": float(r["min_price"]) if r["min_price"] is not None else None,
            "avg_price": float(r["avg_price"]) if r["avg_price"] is not None else None,
            "median_price": float(r["median_price"]) if r["median_price"] is not None else None,
            "p35_price": float(r["p35_price"]) if r["p35_price"] is not None else None,
            "max_price": float(r["max_price"]) if r["max_price"] is not None else None,
            "prices": prices,
            "samples": samples,
        }
    return out


def _is_baseline_fresh(updated_at_iso: str, ttl_hours: float = 24.0) -> bool:
    if not updated_at_iso:
        return False
    try:
        dt = datetime.fromisoformat(updated_at_iso)
    except ValueError:
        return False
    return (datetime.now() - dt).total_seconds() < ttl_hours * 3600.0


def ensure_cycle_baselines(
    conn: sqlite3.Connection,
    origins: List[Dict[str, Any]],
    dest_entries: List[Dict[str, Any]],
    trip_type: str = "roundtrip",
    stay_min: int = 3,
    stay_max: int = 7,
    ttl_hours: float = 24.0,
    prefetched_first_window: Optional[Dict[str, Dict[str, Dict[str, Any]]]] = None,
) -> Dict[str, Dict[str, Any]]:
    """
    Build or refresh cached 180-day (6 x 30-day windows) seasonal price baselines per
    (origin, destination, trip_type) via lightweight Ctrip fuzzySearch batches.

    Cached in SQLite for `ttl_hours` (24h) so routine refreshes add zero network latency.
    Provides real multi-month cycle reference immediately from Day 1 and for fixed dates.
    """
    cached = _load_cycle_baseline_map(conn)
    if not origins or not dest_entries:
        return cached

    today = date.today()
    windows = [
        (
            (today + timedelta(days=1 + i * 30)).isoformat(),
            (today + timedelta(days=(i + 1) * 30)).isoformat(),
        )
        for i in range(6)
    ]
    now_iso = datetime.now().isoformat(timespec="seconds")

    for o in origins:
        o_code = o["code"]
        o_name = o["name"]
        stale_dests: List[Dict[str, Any]] = []
        for d in dest_entries:
            d_code = d["code"]
            if d_code == o_code:
                continue
            bkey = f"{o_code}-{d_code}-{trip_type}"
            existing = cached.get(bkey)
            if existing and existing.get("window_count", 0) >= 2 and _is_baseline_fresh(existing.get("updated_at", ""), ttl_hours):
                continue
            stale_dests.append(d)

        if not stale_dests:
            continue

        # Collect prices across the 6 monthly windows for all stale destinations of this origin
        per_dest_samples: Dict[str, List[Dict[str, Any]]] = {d["code"]: [] for d in stale_dests}
        windows_to_fetch: List[Tuple[int, str, str]] = []

        pre_map = (prefetched_first_window or {}).get(o_code)
        for idx, (b_str, e_str) in enumerate(windows):
            if idx == 0 and pre_map is not None:
                for d in stale_dests:
                    hit = pre_map.get(d["code"])
                    if hit and hit.get("price") and hit.get("source") != "ctrip_fuzzy_ow_pair":
                        per_dest_samples[d["code"]].append(
                            {"window": b_str[:7], "price": float(hit["price"])}
                        )
            else:
                windows_to_fetch.append((idx, b_str, e_str))

        def _fetch_one_window(item: Tuple[int, str, str]) -> Tuple[int, str, Dict[str, Dict[str, Any]]]:
            w_idx, wb, we = item
            res = fetch_ctrip_fuzzy_batch(
                o_code,
                o_name,
                stale_dests,
                wb,
                we,
                trip_type=trip_type,
                stay_min=stay_min,
                stay_max=stay_max,
                timeout=12,
            )
            return w_idx, wb, res

        fetched_windows: List[Tuple[int, str, Dict[str, Dict[str, Any]]]] = []
        if windows_to_fetch:
            with ThreadPoolExecutor(max_workers=2) as pool:
                futs = [pool.submit(_fetch_one_window, item) for item in windows_to_fetch]
                for fut in as_completed(futs):
                    try:
                        fetched_windows.append(fut.result())
                    except Exception:
                        continue
            fetched_windows.sort(key=lambda x: x[0])

        for _, wb, res_map in fetched_windows:
            for d in stale_dests:
                hit = res_map.get(d["code"])
                if hit and hit.get("price"):
                    per_dest_samples[d["code"]].append(
                        {"window": wb[:7], "price": float(hit["price"])}
                    )

        for d in stale_dests:
            d_code = d["code"]
            samples = per_dest_samples.get(d_code) or []
            prices = sorted(float(s["price"]) for s in samples if s.get("price"))
            if len(prices) < 2:
                continue
            bkey = f"{o_code}-{d_code}-{trip_type}"
            min_p = prices[0]
            max_p = prices[-1]
            avg_p = round(sum(prices) / len(prices), 1)
            med_p = round(_percentile(prices, 0.5) or avg_p, 1)
            p35_p = round(_percentile(prices, 0.35) or avg_p, 1)

            conn.execute(
                """
                INSERT INTO route_cycle_baseline (
                    baseline_key, origin, destination, trip_type, updated_at,
                    window_count, min_price, avg_price, median_price, p35_price,
                    max_price, samples_json
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(baseline_key) DO UPDATE SET
                    updated_at=excluded.updated_at,
                    window_count=excluded.window_count,
                    min_price=excluded.min_price,
                    avg_price=excluded.avg_price,
                    median_price=excluded.median_price,
                    p35_price=excluded.p35_price,
                    max_price=excluded.max_price,
                    samples_json=excluded.samples_json
                """,
                (
                    bkey,
                    o_code,
                    d_code,
                    trip_type,
                    now_iso,
                    len(prices),
                    min_p,
                    avg_p,
                    med_p,
                    p35_p,
                    max_p,
                    json.dumps(samples, ensure_ascii=False),
                ),
            )
            cached[bkey] = {
                "baseline_key": bkey,
                "origin": o_code,
                "destination": d_code,
                "trip_type": trip_type,
                "updated_at": now_iso,
                "window_count": len(prices),
                "min_price": min_p,
                "avg_price": avg_p,
                "median_price": med_p,
                "p35_price": p35_p,
                "max_price": max_p,
                "prices": prices,
                "samples": samples,
            }
        conn.commit()

    return cached


def compute_route_stats(
    conn: sqlite3.Connection,
    route_key: str,
    current_price: Optional[float],
    current_fetched_at: Optional[str] = None,
    use_focus: bool = False,
    cycle_baseline: Optional[Dict[str, Any]] = None,
    below_threshold: bool = False,
    current_source: str = "",
    fallback_price_range: Optional[Tuple[float, float]] = None,
) -> Dict[str, Any]:
    """
    Compute 7d/30d avg, 30d min, delta vs previous sample, sparkline, false-alarm-free 30d low,
    and historical-cycle good-price classification (`is_good_price`).

    Anti-Jitter Source Ledger (分账防抖):
      When `current_source` is specified, all time-series comparisons (`prev_price`, `delta`,
      `avg_7d`, `avg_30d`, `min_30d`, `is_30d_low`, `broke_30d_low`, `sparkline`, `history_90d`)
      are strictly partitioned to rows from the SAME canonical provider (`flyai` / `ctrip` /
      `google` / `csair`). This eliminates false price spikes/drops and false 30d-low alerts
      whenever a primary provider temporarily falls back or multiple sources alternate.

    Historical-cycle tiers for `is_good_price`:
      1. `history_90d`: >= 7 distinct calendar days of same-provider local SQLite history with spread.
      2. `cycle_180d`: 6 x 30-day multi-month seasonal baseline from Ctrip fuzzySearch (24h cached).
      3. `google_insights`: Google Flights typical price range [low, high] for overseas routes
         lacking Ctrip 180d baselines.
      4. `history_recent`: local same-provider samples with spread when < 7 distinct days & no baseline.
      5. `insufficient`: fallback to `below_threshold` when no price spread exists yet.
    """
    now = datetime.now()
    cutoff_90d = (now - timedelta(days=90)).isoformat(timespec="seconds")
    cutoff_30d = (now - timedelta(days=30)).isoformat(timespec="seconds")
    cutoff_7d = (now - timedelta(days=7)).isoformat(timespec="seconds")

    price_expr = "COALESCE(focus_price, price)" if use_focus else "price"
    rows = conn.execute(
        f"""
        SELECT fetched_at, {price_expr} AS eff_price, source
        FROM fare_history
        WHERE route_key = ? AND {price_expr} IS NOT NULL AND fetched_at >= ?
        ORDER BY fetched_at ASC, id ASC
        """,
        (route_key, cutoff_90d),
    ).fetchall()

    target_provider = _source_provider(current_source)
    if target_provider:
        filtered_rows = [
            r for r in rows
            if r["eff_price"] is not None and _source_provider(str(r["source"] or "")) == target_provider
        ]
    else:
        filtered_rows = [r for r in rows if r["eff_price"] is not None]

    samples_90d = [(str(r["fetched_at"]), float(r["eff_price"])) for r in filtered_rows]
    samples_30d = [(ts, p) for ts, p in samples_90d if ts >= cutoff_30d]
    prices_90d = [p for _, p in samples_90d]
    prices_30d = [p for _, p in samples_30d]
    prices_7d = [p for ts, p in samples_30d if ts >= cutoff_7d]
    distinct_days = len({ts[:10] for ts, _ in samples_30d})

    avg_7d = round(sum(prices_7d) / len(prices_7d), 1) if prices_7d else None
    avg_30d = round(sum(prices_30d) / len(prices_30d), 1) if prices_30d else None
    min_30d = min(prices_30d) if prices_30d else None
    max_30d = max(prices_30d) if prices_30d else None

    if current_fetched_at:
        prior_prices = [p for ts, p in samples_30d if ts < current_fetched_at]
    else:
        prior_prices = prices_30d[:-1] if len(prices_30d) >= 2 else []

    prior_min = min(prior_prices) if prior_prices else None
    prev_price = prior_prices[-1] if prior_prices else None

    delta = None
    if current_price is not None and prev_price is not None:
        delta = round(current_price - prev_price, 1)

    drop_vs_7d_pct = None
    if current_price is not None and avg_7d and avg_7d > 0:
        drop_vs_7d_pct = round(((current_price - avg_7d) / avg_7d) * 100.0, 1)

    has_variation = (
        min_30d is not None and max_30d is not None and (max_30d - min_30d) >= 1.0
    )
    is_30d_low = bool(
        current_price is not None
        and min_30d is not None
        and distinct_days >= 3
        and has_variation
        and current_price <= min_30d
    )
    broke_30d_low = bool(
        current_price is not None
        and prior_min is not None
        and distinct_days >= 3
        and current_price < prior_min
    )

    # Daily-bucketed 90d local history (prevents single-day multi-refresh bias)
    daily_min_map: Dict[str, float] = {}
    for ts, p in samples_90d:
        day = ts[:10]
        if day not in daily_min_map or p < daily_min_map[day]:
            daily_min_map[day] = p
    daily_prices_90d = list(daily_min_map.values())
    distinct_days_90d = len(daily_prices_90d)
    local_daily_spread = (
        (max(daily_prices_90d) - min(daily_prices_90d)) if len(daily_prices_90d) >= 2 else 0.0
    )

    baseline_prices = [
        float(p) for p in ((cycle_baseline or {}).get("prices") or []) if p is not None and float(p) > 0
    ]
    baseline_spread = (
        (max(baseline_prices) - min(baseline_prices)) if len(baseline_prices) >= 2 else 0.0
    )
    local_raw_spread = (max(prices_90d) - min(prices_90d)) if len(prices_90d) >= 2 else 0.0

    gf_ref_prices: List[float] = []
    if (
        fallback_price_range
        and len(fallback_price_range) == 2
        and fallback_price_range[0] > 0
        and fallback_price_range[1] > fallback_price_range[0]
    ):
        lo_g, hi_g = float(fallback_price_range[0]), float(fallback_price_range[1])
        gf_ref_prices = [lo_g, round((lo_g + hi_g) / 2.0, 1), hi_g]

    ref_prices: List[float] = []
    cycle_source = "insufficient"
    if distinct_days_90d >= 7 and local_daily_spread >= 1.0:
        ref_prices = daily_prices_90d
        cycle_source = "history_90d"
    elif len(baseline_prices) >= 2 and baseline_spread >= 1.0:
        ref_prices = baseline_prices
        cycle_source = "cycle_180d"
    elif gf_ref_prices:
        ref_prices = gf_ref_prices
        cycle_source = "google_insights"
    elif distinct_days_90d >= 2 and local_daily_spread >= 1.0:
        ref_prices = daily_prices_90d
        cycle_source = "history_recent"
    elif len(prices_90d) >= 2 and local_raw_spread >= 1.0:
        ref_prices = prices_90d
        cycle_source = "history_recent"

    cycle_avg: Optional[float] = None
    cycle_min: Optional[float] = None
    cycle_max: Optional[float] = None
    cycle_diff_pct: Optional[float] = None
    is_good_price = False

    if ref_prices and current_price is not None:
        sorted_ref = sorted(ref_prices)
        cycle_min = sorted_ref[0]
        cycle_max = sorted_ref[-1]
        cycle_avg = round(sum(sorted_ref) / len(sorted_ref), 1)
        cycle_p35 = _percentile(sorted_ref, 0.35)
        if cycle_avg > 0:
            cycle_diff_pct = round(((current_price - cycle_avg) / cycle_avg) * 100.0, 1)
        is_good_price = bool(
            is_30d_low
            or (cycle_avg > 0 and current_price <= cycle_avg * 0.95)
            or (
                cycle_p35 is not None
                and current_price <= cycle_p35
                and cycle_avg > 0
                and current_price <= cycle_avg * 0.97
            )
        )
    elif current_price is not None:
        if baseline_prices:
            cycle_min = min(baseline_prices)
            cycle_max = max(baseline_prices)
            cycle_avg = round(sum(baseline_prices) / len(baseline_prices), 1)
            cycle_source = "cycle_180d_flat"
            if cycle_avg > 0:
                cycle_diff_pct = round(((current_price - cycle_avg) / cycle_avg) * 100.0, 1)
        else:
            cycle_min = min_30d
            cycle_max = max_30d
            cycle_avg = avg_30d
            if cycle_avg and cycle_avg > 0:
                cycle_diff_pct = round(((current_price - cycle_avg) / cycle_avg) * 100.0, 1)
        is_good_price = bool(below_threshold)

    sparkline = prices_30d[-12:]
    return {
        "prev_price": prev_price,
        "delta": delta,
        "avg_7d": avg_7d,
        "avg_30d": avg_30d,
        "min_30d": min_30d,
        "drop_vs_7d_pct": drop_vs_7d_pct,
        "is_30d_low": is_30d_low,
        "broke_30d_low": broke_30d_low,
        "samples_30d": len(prices_30d),
        "distinct_days_30d": distinct_days,
        "sparkline": sparkline,
        "is_good_price": is_good_price,
        "cycle_avg": cycle_avg,
        "cycle_min": cycle_min,
        "cycle_max": cycle_max,
        "cycle_diff_pct": cycle_diff_pct,
        "cycle_source": cycle_source,
        "ledger_provider": target_provider,
    }


def last_valid_record(conn: sqlite3.Connection, route_key: str) -> Optional[Dict[str, Any]]:
    row = conn.execute(
        """
        SELECT *
        FROM fare_history
        WHERE route_key = ? AND price IS NOT NULL
        ORDER BY fetched_at DESC, price ASC, id DESC
        LIMIT 1
        """,
        (route_key,),
    ).fetchone()
    return dict(row) if row else None


def should_alert(
    conn: sqlite3.Connection, route_key: str, cooldown_hours: float
) -> bool:
    cutoff = (datetime.now() - timedelta(hours=cooldown_hours)).isoformat(timespec="seconds")
    row = conn.execute(
        "SELECT 1 FROM alert_log WHERE route_key = ? AND alerted_at >= ? LIMIT 1",
        (route_key, cutoff),
    ).fetchone()
    return row is None


def record_alert(
    conn: sqlite3.Connection,
    route_key: str,
    price: float,
    threshold: Optional[float],
    reason: str,
) -> None:
    conn.execute(
        "INSERT INTO alert_log (route_key, alerted_at, price, threshold, reason) VALUES (?, ?, ?, ?, ?)",
        (route_key, datetime.now().isoformat(timespec="seconds"), price, threshold, reason),
    )
    conn.commit()


def send_macos_notification(title: str, subtitle: str, body: str) -> None:
    """Emit a native macOS Notification Center banner safely via osascript."""
    def esc(s: str) -> str:
        return s.replace("\\", "\\\\").replace('"', '\\"')

    script = (
        f'display notification "{esc(body)}" '
        f'with title "{esc(title)}" subtitle "{esc(subtitle)}" sound name "Glass"'
    )
    try:
        subprocess.run(["/usr/bin/osascript", "-e", script], capture_output=True, timeout=5)
    except Exception:
        pass


# ---------------------------------------------------------------------------
# Data Sources (Round-Trip & One-Way)
# ---------------------------------------------------------------------------
def find_flyai_bin() -> Optional[str]:
    local = PROJECT_DIR / "node_modules" / ".bin" / "flyai"
    if local.exists():
        return str(local)
    return shutil.which("flyai")


def load_flyai_env() -> Dict[str, str]:
    env = os.environ.copy()
    extra_paths = [
        str(PROJECT_DIR / "node_modules" / ".bin"),
        "/usr/local/bin",
        "/opt/homebrew/bin",
        str(Path.home() / ".local" / "bin"),
    ]
    current_path = env.get("PATH", "/usr/bin:/bin")
    env["PATH"] = ":".join(extra_paths) + ":" + current_path

    flyai_env_file = Path.home() / ".flyai" / "env"
    if flyai_env_file.exists():
        try:
            for line in flyai_env_file.read_text(encoding="utf-8").splitlines():
                line = line.strip()
                if not line or line.startswith("#"):
                    continue
                if line.startswith("export "):
                    line = line[len("export ") :].strip()
                if "=" in line:
                    k, v = line.split("=", 1)
                    env[k.strip()] = v.strip().strip('"').strip("'")
        except Exception:
            pass
    return env


def ctrip_web_url(origin: str, dest: str, depart_date: str, return_date: str = "") -> str:
    o = origin.lower()
    d = dest.lower()
    if return_date:
        return (
            f"https://flights.ctrip.com/online/list/round-{o}-{d}"
            f"?depdate={depart_date}_{return_date}&cabin=y_s_c_f&adult=1"
        )
    return (
        f"https://flights.ctrip.com/online/list/oneway-{o}-{d}"
        f"?depdate={depart_date}&cabin=y_s_c_f&adult=1"
    )


def fetch_ctrip_fuzzy_batch(
    origin_code: str,
    origin_name: str,
    destinations: List[Dict[str, str]],
    start_date: str,
    end_date: str,
    trip_type: str = "roundtrip",
    stay_min: int = 3,
    stay_max: int = 7,
    exact_return_date: str = "",
    timeout: int = 20,
) -> Dict[str, Dict[str, Any]]:
    """
    Single lightweight HTTP POST to Ctrip fuzzySearch for one origin -> multiple destinations.
    Supports:
      - Round-trip (tt=2) with inclusive stay range sr={"min": N, "max": M}.
        Note: Ctrip sr counts inclusive calendar days: (return_date - depart_date).days + 1.
      - One-way (tt=1) with sr=None.
    """
    if not destinations:
        return {}

    is_rt = (trip_type == "roundtrip") or bool(exact_return_date)
    tt = 2 if is_rt else 1
    sr: Optional[Dict[str, int]] = None
    if is_rt:
        if exact_return_date:
            try:
                d_dep = date.fromisoformat(start_date)
                d_ret = date.fromisoformat(exact_return_date)
                inclusive_days = max(1, (d_ret - d_dep).days + 1)
                sr = {"min": inclusive_days, "max": inclusive_days}
            except ValueError:
                sr = {"min": max(1, stay_min), "max": max(stay_min, stay_max)}
        else:
            s_min = max(2, min(30, int(stay_min)))
            s_max = max(s_min, min(30, int(stay_max)))
            sr = {"min": s_min, "max": s_max}

    acs = [{"ct": 1, "code": d["code"], "name": d["name"]} for d in destinations]
    payload = {
        "tt": tt,
        "source": "online_special_search",
        "st": 18,
        "segments": [
            {
                "dcs": [{"ct": 1, "code": origin_code, "name": origin_name}],
                "acs": acs,
                "dow": [],
                "sr": sr,
                "drl": [{"begin": start_date, "end": end_date}],
                "ddate": None,
            }
        ],
        "filters": None,
    }
    data = curl_json(
        "https://m.ctrip.com/restapi/soa2/19728/fuzzySearch",
        method="POST",
        payload=payload,
        headers={
            "Origin": "https://flights.ctrip.com",
            "Referer": "https://flights.ctrip.com/fuzzysearch/search",
        },
        timeout=timeout,
    )
    if not isinstance(data, dict):
        return {}

    target_codes = {normalize_city(d["code"])[0] for d in destinations}
    results: Dict[str, Dict[str, Any]] = {}
    for route in data.get("routes") or []:
        dc = route.get("departCity") or {}
        dc_raw = (dc.get("code") or "").upper()
        dc_norm = normalize_city(dc_raw)[0] if dc_raw else origin_code
        if dc_norm != origin_code and dc_raw != origin_code:
            continue

        ac = route.get("arriveCity") or {}
        raw_code = (ac.get("code") or "").upper()
        norm_code, norm_name, _ = normalize_city(raw_code)
        if norm_code not in target_codes and raw_code not in target_codes:
            continue
        key = norm_code if norm_code in target_codes else raw_code
        pls = route.get("pl") or []
        valid_pls = []
        for p in pls:
            try:
                price = float(p["price"])
                dep = str(p.get("departDate") or "")
                ret = str(p.get("returnDate") or "") if is_rt else ""
                if price <= 0 or not dep:
                    continue
                if is_rt and not ret:
                    continue
                if exact_return_date and (dep != start_date or ret != exact_return_date):
                    continue
                valid_pls.append(
                    {
                        "depart_date": dep,
                        "return_date": ret,
                        "price": price,
                    }
                )
            except (KeyError, TypeError, ValueError):
                continue
        if not valid_pls:
            continue
        valid_pls.sort(key=lambda x: x["price"])
        best = valid_pls[0]
        existing = results.get(key)
        if existing is None or best["price"] < existing["price"]:
            results[key] = {
                "price": best["price"],
                "depart_date": best["depart_date"],
                "return_date": best["return_date"],
                "alt_dates": valid_pls[:3],
                "source": "ctrip_fuzzy_rt" if is_rt else "ctrip_fuzzy",
                "jump_url": ctrip_web_url(origin_code, key, best["depart_date"], best["return_date"]),
                "dest_name": ac.get("name") or norm_name,
            }
    return results


def fetch_ctrip_fuzzy_ow_pair(
    origin_code: str,
    origin_name: str,
    dest_code: str,
    dest_name: str,
    start_date: str,
    end_date: str,
    stay_min: int = 3,
    stay_max: int = 7,
    exact_return_date: str = "",
    timeout: int = 16,
) -> Optional[Dict[str, Any]]:
    """
    Lightweight round-trip fallback for cold/long-tail routes missing from Ctrip's
    precomputed round-trip fuzzySearch pool: stitches Ctrip one-way outbound (O->D)
    + one-way return (D->O) within the configured inclusive stay window.
    """
    out_map = fetch_ctrip_fuzzy_batch(
        origin_code,
        origin_name,
        [{"code": dest_code, "name": dest_name}],
        start_date,
        end_date,
        trip_type="oneway",
        timeout=timeout,
    )
    out_hit = out_map.get(dest_code)
    if not out_hit or not out_hit.get("price"):
        return None

    raw_out = out_hit.get("alt_dates") or [
        {"depart_date": out_hit.get("depart_date", ""), "price": out_hit["price"]}
    ]
    out_candidates: List[Dict[str, Any]] = []
    for item in raw_out:
        dep = str(item.get("depart_date") or "")
        try:
            p = float(item["price"])
            if p <= 0 or not dep:
                continue
            if exact_return_date:
                if dep != start_date:
                    continue
            elif dep < start_date or dep > end_date:
                continue
            out_candidates.append({"depart_date": dep, "price": p})
        except (KeyError, TypeError, ValueError):
            continue
    if not out_candidates:
        return None
    out_candidates.sort(key=lambda x: x["price"])

    pairs: List[Dict[str, Any]] = []
    if exact_return_date:
        ret_map = fetch_ctrip_fuzzy_batch(
            dest_code,
            dest_name,
            [{"code": origin_code, "name": origin_name}],
            exact_return_date,
            exact_return_date,
            trip_type="oneway",
            timeout=timeout,
        )
        ret_hit = ret_map.get(origin_code)
        if not ret_hit or not ret_hit.get("price"):
            return None
        raw_ret = ret_hit.get("alt_dates") or [
            {"depart_date": ret_hit.get("depart_date", ""), "price": ret_hit["price"]}
        ]
        matched_ret = [
            float(r["price"])
            for r in raw_ret
            if str(r.get("depart_date") or "") == exact_return_date and float(r.get("price") or 0) > 0
        ]
        if not matched_ret:
            return None
        ret_p = min(matched_ret)
        out_p = out_candidates[0]["price"]
        pairs.append(
            {
                "depart_date": start_date,
                "return_date": exact_return_date,
                "price": round(out_p + ret_p, 1),
                "stay_dev": 0,
            }
        )
    else:
        s_min = max(2, min(30, int(stay_min)))
        s_max = max(s_min, min(30, int(stay_max)))
        # Pass 1: query return OW strictly inside each outbound candidate's inclusive stay range
        for oc in out_candidates[:3]:
            try:
                d_dep = date.fromisoformat(oc["depart_date"])
            except ValueError:
                continue
            ret_begin = (d_dep + timedelta(days=max(1, s_min - 1))).isoformat()
            ret_end = (d_dep + timedelta(days=max(s_min, s_max) - 1)).isoformat()
            ret_map = fetch_ctrip_fuzzy_batch(
                dest_code,
                dest_name,
                [{"code": origin_code, "name": origin_name}],
                ret_begin,
                ret_end,
                trip_type="oneway",
                timeout=timeout,
            )
            ret_hit = ret_map.get(origin_code)
            if not ret_hit or not ret_hit.get("price"):
                continue
            raw_ret = ret_hit.get("alt_dates") or [
                {"depart_date": ret_hit.get("depart_date", ""), "price": ret_hit["price"]}
            ]
            for rc in raw_ret:
                ret_d = str(rc.get("depart_date") or "")
                try:
                    d_ret = date.fromisoformat(ret_d)
                    rp = float(rc["price"])
                except (KeyError, TypeError, ValueError):
                    continue
                if rp <= 0 or d_ret <= d_dep:
                    continue
                inc_days = (d_ret - d_dep).days + 1
                if s_min <= inc_days <= s_max:
                    pairs.append(
                        {
                            "depart_date": oc["depart_date"],
                            "return_date": ret_d,
                            "price": round(oc["price"] + rp, 1),
                            "stay_dev": 0,
                        }
                    )

        # Pass 2: if exact stay window had no OW return cache, widen stay up to +7d
        if not pairs:
            try:
                dep_dates = [date.fromisoformat(oc["depart_date"]) for oc in out_candidates[:3]]
                wide_max = min(30, max(s_max + 7, 14))
                w_begin = (min(dep_dates) + timedelta(days=max(1, s_min - 1))).isoformat()
                w_end = (max(dep_dates) + timedelta(days=wide_max - 1)).isoformat()
                ret_map = fetch_ctrip_fuzzy_batch(
                    dest_code,
                    dest_name,
                    [{"code": origin_code, "name": origin_name}],
                    w_begin,
                    w_end,
                    trip_type="oneway",
                    timeout=timeout,
                )
                ret_hit = ret_map.get(origin_code)
                if ret_hit and ret_hit.get("price"):
                    raw_ret = ret_hit.get("alt_dates") or [
                        {"depart_date": ret_hit.get("depart_date", ""), "price": ret_hit["price"]}
                    ]
                    for oc in out_candidates[:3]:
                        d_dep = date.fromisoformat(oc["depart_date"])
                        for rc in raw_ret:
                            ret_d = str(rc.get("depart_date") or "")
                            try:
                                d_ret = date.fromisoformat(ret_d)
                                rp = float(rc["price"])
                            except (KeyError, TypeError, ValueError):
                                continue
                            if rp <= 0 or d_ret <= d_dep:
                                continue
                            inc_days = (d_ret - d_dep).days + 1
                            if s_min <= inc_days <= wide_max:
                                dev = 0 if inc_days <= s_max else (inc_days - s_max)
                                pairs.append(
                                    {
                                        "depart_date": oc["depart_date"],
                                        "return_date": ret_d,
                                        "price": round(oc["price"] + rp, 1),
                                        "stay_dev": dev,
                                    }
                                )
            except ValueError:
                pass

    if not pairs:
        return None

    # Deduplicate by (depart_date, return_date) keeping lowest price, prefer exact stay match
    dedup: Dict[Tuple[str, str], Dict[str, Any]] = {}
    for p in pairs:
        k = (p["depart_date"], p["return_date"])
        if k not in dedup or p["price"] < dedup[k]["price"]:
            dedup[k] = p
    ordered = sorted(dedup.values(), key=lambda x: (x["stay_dev"], x["price"]))
    best = ordered[0]
    return {
        "price": best["price"],
        "depart_date": best["depart_date"],
        "return_date": best["return_date"],
        "alt_dates": [
            {
                "depart_date": x["depart_date"],
                "return_date": x["return_date"],
                "price": x["price"],
            }
            for x in ordered[:3]
        ],
        "source": "ctrip_fuzzy_ow_pair",
        "jump_url": ctrip_web_url(origin_code, dest_code, best["depart_date"], best["return_date"]),
        "dest_name": out_hit.get("dest_name") or dest_name,
    }


BARGAIN_INTL_COUNTRIES: List[str] = [
    "JP", "KR", "TH", "VN", "MY", "SG", "PH", "ID",
    "KH", "LA", "MM", "BN", "MV", "LK",
    "AE", "QA", "TR",
    "AU", "NZ",
    "GB", "FR", "DE", "IT", "ES",
    "RU", "KZ", "UZ", "EG",
    "US", "CA",
    "TW", "MO", "HK",
]

BARGAIN_NAME_OVERRIDES: Dict[str, str] = {
    "CRK": "克拉克",
    "KHH": "高雄",
    "TPE": "台北",
    "RMQ": "台中",
    "HKG": "香港",
    "MFM": "澳门",
    "PQC": "富国岛",
    "DAD": "岘港",
    "NHA": "芽庄",
    "CXR": "芽庄",
    "SUB": "泗水",
    "SGN": "胡志明",
    "DLI": "大叻",
    "CJU": "济州岛",
    "ROR": "帕劳",
    "TAE": "大邱",
}


def clean_bargain_city_name(code: str, raw_name: str) -> str:
    up = (code or "").upper()
    if up in BARGAIN_NAME_OVERRIDES:
        return BARGAIN_NAME_OVERRIDES[up]
    if up in BY_CODE:
        return BY_CODE[up]["name"]
    name = (raw_name or up).strip()
    if name.startswith("中国") and len(name) >= 4:
        name = name[2:]
    return name


def fetch_ctrip_country_deals(
    origin_code: str,
    origin_name: str,
    depart_date: str,
    return_date: str = "",
    trip_type: str = "roundtrip",
    scope: str = "intl",
    timeout: int = 20,
) -> List[Dict[str, Any]]:
    """
    Broad destination discovery for exact fixed dates via a single Ctrip fuzzySearch POST
    using ISO-2 country targets (ct=2). Returns all discovered cities matching exact dates
    and requested scope ("intl" | "all" | "domestic").
    """
    is_rt = (trip_type == "roundtrip") or bool(return_date)
    tt = 2 if is_rt else 1
    sr: Optional[Dict[str, int]] = None
    if is_rt:
        try:
            d_dep = date.fromisoformat(depart_date)
            d_ret = date.fromisoformat(return_date)
            inclusive_days = max(1, (d_ret - d_dep).days + 1)
            sr = {"min": inclusive_days, "max": inclusive_days}
        except ValueError:
            return []

    if scope == "domestic":
        countries = ["CN"]
    elif scope == "all":
        countries = ["CN"] + BARGAIN_INTL_COUNTRIES
    else:
        countries = BARGAIN_INTL_COUNTRIES

    acs = [{"ct": 2, "code": c, "name": c} for c in countries]
    payload = {
        "tt": tt,
        "source": "online_special_search",
        "st": 18,
        "segments": [
            {
                "dcs": [{"ct": 1, "code": origin_code, "name": origin_name}],
                "acs": acs,
                "dow": [],
                "sr": sr,
                "drl": [{"begin": depart_date, "end": depart_date}],
                "ddate": None,
            }
        ],
        "filters": None,
    }
    data = curl_json(
        "https://m.ctrip.com/restapi/soa2/19728/fuzzySearch",
        method="POST",
        payload=payload,
        headers={
            "Origin": "https://flights.ctrip.com",
            "Referer": "https://flights.ctrip.com/fuzzysearch/search",
        },
        timeout=timeout,
    )
    if not isinstance(data, dict):
        return []

    o_info = BY_CODE.get(origin_code.upper())
    best_by_city: Dict[str, Dict[str, Any]] = {}

    for route in data.get("routes") or []:
        dc = route.get("departCity") or {}
        dc_raw = (dc.get("code") or "").upper()
        dc_norm = normalize_city(dc_raw)[0] if dc_raw else origin_code
        if dc_norm != origin_code and dc_raw != origin_code:
            continue

        ac = route.get("arriveCity") or {}
        raw_code = (ac.get("code") or "").upper()
        if not raw_code:
            continue
        if raw_code in BY_CODE:
            city_code = BY_CODE[raw_code]["city_code"].upper()
        else:
            city_code = raw_code
        if city_code == origin_code or raw_code == origin_code:
            continue

        is_intl = bool(ac.get("isIntl"))
        if scope == "intl" and not is_intl:
            continue
        if scope == "domestic" and is_intl:
            continue

        pls = route.get("pl") or []
        best_price: Optional[float] = None
        for p in pls:
            try:
                price = float(p["price"])
                dep = str(p.get("departDate") or "")
                ret = str(p.get("returnDate") or "") if is_rt else ""
                if price <= 0 or dep != depart_date:
                    continue
                if is_rt and ret != return_date:
                    continue
                if best_price is None or price < best_price:
                    best_price = price
            except (KeyError, TypeError, ValueError):
                continue

        if best_price is None:
            continue

        # Compute great-circle distance (used to exclude neighbor cities & score long-haul steals)
        dist_km = 0.0
        try:
            d_lat = float(dc.get("lat") or (o_info["lat"] if o_info else 0.0))
            d_lon = float(dc.get("lon") or (o_info["lon"] if o_info else 0.0))
            a_lat = float(ac.get("lat") or (BY_CODE[city_code]["lat"] if city_code in BY_CODE else 0.0))
            a_lon = float(ac.get("lon") or (BY_CODE[city_code]["lon"] if city_code in BY_CODE else 0.0))
            if (d_lat or d_lon) and (a_lat or a_lon):
                dist_km = round(haversine_km(d_lat, d_lon, a_lat, a_lon), 1)
        except (TypeError, ValueError):
            dist_km = 0.0

        # Skip ultra-close neighboring cities (e.g., SZX <-> HKG / MFM / CAN)
        if 0 < dist_km < 160.0:
            continue

        city_name = clean_bargain_city_name(city_code, str(ac.get("name") or city_code))
        country = str(ac.get("countryName") or ("境外" if is_intl else "中国"))
        if city_code in ("TPE", "KHH", "RMQ"):
            country = "中国台湾"
        elif city_code == "HKG":
            country = "中国香港"
        elif city_code == "MFM":
            country = "中国澳门"

        prev = best_by_city.get(city_code)
        if prev is None or best_price < prev["price"]:
            best_by_city[city_code] = {
                "origin": origin_code,
                "origin_name": origin_name,
                "to": city_code,
                "to_name": city_name,
                "country": country,
                "is_intl": is_intl,
                "depart_date": depart_date,
                "return_date": return_date if is_rt else "",
                "trip_type": "roundtrip" if is_rt else "oneway",
                "price": best_price,
                "distance_km": dist_km,
                "source": "ctrip_bargain_rt" if is_rt else "ctrip_bargain",
                "jump_url": ctrip_web_url(origin_code, city_code, depart_date, return_date if is_rt else ""),
            }

    return list(best_by_city.values())


def fetch_csair_minprice(
    origin_code: str, dest_codes: List[str], start_date: str, end_date: str
) -> Dict[str, Dict[str, Any]]:
    """Lightweight China Southern domestic one-way fallback API."""
    cmd = [
        "/usr/bin/curl",
        "-sS",
        "-m",
        "12",
        "https://b2c.csair.cn/portal/minPrice/queryMinPriceInAirLines?jsoncallback=getMinPrice&inter=N&callback=getMinPrice",
    ]
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=15)
        if proc.returncode != 0:
            return {}
        m = re.search(r"\w+\((.*)\)\s*$", proc.stdout.strip())
        if not m:
            return {}
        data = json.loads(m.group(1))
    except Exception:
        return {}

    target = set(dest_codes)
    out: Dict[str, Dict[str, Any]] = {}
    for ff in data.get("FROMOFLIGHTS") or []:
        if (ff.get("DEPCITY") or "").upper() != origin_code:
            continue
        for fl in ff.get("FLIGHT") or []:
            ar = (fl.get("ARCITY") or "").upper()
            dep = str(fl.get("DEPDATE") or "")
            if ar not in target or not (start_date <= dep <= end_date):
                continue
            try:
                price = float(fl["MINPRICE"])
            except (KeyError, TypeError, ValueError):
                continue
            if price <= 0:
                continue
            prev = out.get(ar)
            if prev is None or price < prev["price"]:
                out[ar] = {
                    "price": price,
                    "depart_date": dep,
                    "return_date": "",
                    "source": "csair_min",
                    "jump_url": ctrip_web_url(origin_code, ar, dep),
                }
    return out


def _run_flyai(args: List[str]) -> Optional[Dict[str, Any]]:
    flyai_bin = find_flyai_bin()
    if not flyai_bin:
        return None
    env = load_flyai_env()
    cmd = [flyai_bin, "search-flight"] + args
    for attempt in range(2):
        try:
            proc = subprocess.run(cmd, capture_output=True, text=True, timeout=30, env=env)
            if proc.returncode != 0 or not proc.stdout.strip():
                return None
            data = json.loads(proc.stdout)
            msg = str(data.get("message") or "").lower() if isinstance(data, dict) else ""
            if ("sentinelblock" in msg or "blockexception" in msg) and attempt == 0:
                time.sleep(5)
                continue
            return data if isinstance(data, dict) else None
        except Exception:
            if attempt == 0:
                time.sleep(2)
            else:
                return None
    return None


def _flyai_endpoint_matches(
    expected_code: str,
    expected_name: str,
    actual_city_code: str,
    actual_station_code: str,
    actual_city_name: str,
) -> bool:
    """
    Verify that a FlyAI segment endpoint actually matches the requested city.
    Guards against Fliggy FlyAI silently degrading unrecognized place names
    (e.g. '济州' or 'Jeju') into an anywhere/cheapest-international search (e.g. HAN).
    """
    exp_code = (expected_code or "").strip().upper()
    exp_name = (expected_name or "").strip()
    act_city = (actual_city_code or "").strip().upper()
    act_station = (actual_station_code or "").strip().upper()
    act_name = (actual_city_name or "").strip()

    if _is_iata_code(exp_code):
        exp_norm = normalize_city(exp_code)[0]
        candidates = set()
        for raw in (act_city, act_station):
            if raw:
                candidates.add(raw)
                candidates.add(normalize_city(raw)[0])
        return (exp_code in candidates) or (exp_norm in candidates)

    if not exp_name or not act_name:
        return False
    en_low = exp_name.lower()
    an_low = act_name.lower()
    return en_low == an_low or en_low in an_low or an_low in en_low


def _parse_flyai_items(
    data: Optional[Dict[str, Any]],
    expected_origin_code: str = "",
    expected_origin_name: str = "",
    expected_dest_code: str = "",
    expected_dest_name: str = "",
    expected_depart_date: str = "",
    expected_return_date: str = "",
    depart_date_range: Optional[Tuple[str, str]] = None,
    require_roundtrip: bool = False,
) -> List[Dict[str, Any]]:
    if not data:
        return []
    item_list = (data.get("data") or {}).get("itemList") if isinstance(data.get("data"), dict) else None
    if not item_list:
        return []
    parsed: List[Dict[str, Any]] = []
    for item in item_list:
        try:
            price = float(item.get("ticketPrice") or 0)
            if price <= 0:
                continue
            journeys = item.get("journeys") or []
            if not journeys:
                continue
            j0 = journeys[0]
            segs = j0.get("segments") or []
            if not segs:
                continue
            s0, s_last = segs[0], segs[-1]

            out_dep_city = str(s0.get("depCityCode") or "").upper()
            out_dep_station = str(s0.get("depStationCode") or "").upper()
            out_dep_name = str(s0.get("depCityName") or "")
            out_arr_city = str(s_last.get("arrCityCode") or "").upper()
            out_arr_station = str(s_last.get("arrStationCode") or "").upper()
            out_arr_name = str(s_last.get("arrCityName") or "")

            if (expected_origin_code or expected_origin_name) and not _flyai_endpoint_matches(
                expected_origin_code, expected_origin_name, out_dep_city, out_dep_station, out_dep_name
            ):
                continue
            if (expected_dest_code or expected_dest_name) and not _flyai_endpoint_matches(
                expected_dest_code, expected_dest_name, out_arr_city, out_arr_station, out_arr_name
            ):
                continue

            dep_dt = str(s0.get("depDateTime") or "")
            arr_dt = str(s_last.get("arrDateTime") or "")
            dep_date = dep_dt[:10] if len(dep_dt) >= 10 else ""
            dep_hm = dep_dt[11:16] if len(dep_dt) >= 16 else ""
            arr_hm = arr_dt[11:16] if len(arr_dt) >= 16 else ""
            dur = int(j0.get("totalDuration") or item.get("totalDuration") or 0)

            if expected_depart_date and dep_date != expected_depart_date:
                continue
            if depart_date_range:
                d_start, d_end = depart_date_range
                if not dep_date or not (d_start <= dep_date <= d_end):
                    continue

            ret_date = ""
            if expected_return_date or require_roundtrip:
                if len(journeys) < 2:
                    continue
                r_segs = journeys[1].get("segments") or []
                if not r_segs:
                    continue
                r0, r_last = r_segs[0], r_segs[-1]
                if (expected_dest_code or expected_dest_name) and not _flyai_endpoint_matches(
                    expected_dest_code,
                    expected_dest_name,
                    str(r0.get("depCityCode") or ""),
                    str(r0.get("depStationCode") or ""),
                    str(r0.get("depCityName") or ""),
                ):
                    continue
                if (expected_origin_code or expected_origin_name) and not _flyai_endpoint_matches(
                    expected_origin_code,
                    expected_origin_name,
                    str(r_last.get("arrCityCode") or ""),
                    str(r_last.get("arrStationCode") or ""),
                    str(r_last.get("arrCityName") or ""),
                ):
                    continue
                r_dep_dt = str(r0.get("depDateTime") or "")
                ret_date = r_dep_dt[:10] if len(r_dep_dt) >= 10 else ""
                if expected_return_date and ret_date != expected_return_date:
                    continue
                if not ret_date or (dep_date and ret_date < dep_date):
                    continue
            elif len(journeys) >= 2:
                r_segs = journeys[1].get("segments") or []
                if r_segs:
                    r_dep_dt = str(r_segs[0].get("depDateTime") or "")
                    ret_date = r_dep_dt[:10] if len(r_dep_dt) >= 10 else ""

            all_direct = all(
                (j.get("journeyType") == "直达" and len(j.get("segments") or []) == 1)
                for j in journeys
            )
            all_flight_nos = [
                str(s.get("marketingTransportNo") or "").upper()
                for j in journeys
                for s in (j.get("segments") or [])
            ]

            parsed.append(
                {
                    "price": price,
                    "depart_date": dep_date,
                    "return_date": ret_date,
                    "depart_time": dep_hm,
                    "arrive_time": arr_hm,
                    "duration_min": dur,
                    "is_direct": all_direct,
                    "airline": str(s0.get("marketingTransportName") or ""),
                    "flight_no": str(s0.get("marketingTransportNo") or ""),
                    "all_flight_nos": all_flight_nos,
                    "dep_city_code": out_dep_city,
                    "arr_city_code": out_arr_city,
                    "jump_url": str(item.get("jumpUrl") or ""),
                    "source": "flyai",
                }
            )
        except Exception:
            continue
    return parsed


def fetch_flyai_range(
    origin_name: str,
    dest_name: str,
    start_date: str,
    end_date: str,
    trip_type: str = "roundtrip",
    stay_min: int = 3,
    stay_max: int = 7,
    origin_code: str = "",
    dest_code: str = "",
) -> Optional[Dict[str, Any]]:
    """Fallback explore query via FlyAI date range search (strictly validated by IATA & dates)."""
    o_arg = origin_code.upper() if _is_iata_code(origin_code) else origin_name
    d_arg = dest_code.upper() if _is_iata_code(dest_code) else dest_name
    args = [
        "--origin",
        o_arg,
        "--destination",
        d_arg,
        "--dep-date-start",
        start_date,
        "--dep-date-end",
        end_date,
        "--sort-type",
        "3",
    ]
    if trip_type == "roundtrip":
        try:
            s_dt = date.fromisoformat(start_date)
            e_dt = date.fromisoformat(end_date)
            back_start = (s_dt + timedelta(days=max(1, stay_min - 1))).isoformat()
            back_end = (e_dt + timedelta(days=max(stay_min, stay_max) - 1)).isoformat()
            args += ["--back-date-start", back_start, "--back-date-end", back_end]
        except ValueError:
            pass
    data = _run_flyai(args)
    items = _parse_flyai_items(
        data,
        expected_origin_code=origin_code,
        expected_origin_name=origin_name,
        expected_dest_code=dest_code,
        expected_dest_name=dest_name,
        depart_date_range=(start_date, end_date),
        require_roundtrip=(trip_type == "roundtrip"),
    )
    if not items:
        return None
    items.sort(key=lambda x: x["price"])
    best = items[0]
    best["source"] = "flyai_range_rt" if trip_type == "roundtrip" else "flyai_range"
    return best


def _filter_itineraries_by_duration(
    items: List[Dict[str, Any]],
    max_duration_min: int = 0,
) -> List[Dict[str, Any]]:
    """
    Prune extreme detour / ultra-long layover itineraries while staying transcontinental-safe:
      - max_duration_min < 0 : unlimited (disabled)
      - max_duration_min == 0: smart adaptive anti-detour cap based on shortest itinerary
                               cap = max(480, min(min_dur * 1.75, min_dur + 480))
      - max_duration_min > 0 : explicit cap in minutes; if all options exceed it (e.g. 21h
                               transcontinental route under 12h global cap), gracefully falls
                               back to adaptive cap min(min_dur * 1.6, min_dur + 420) so 38h+
                               detours are still pruned.
    """
    if not items or max_duration_min < 0:
        return items
    valid_durs = [int(it.get("duration_min") or 0) for it in items if int(it.get("duration_min") or 0) > 0]
    if not valid_durs:
        return items
    min_dur = min(valid_durs)

    if max_duration_min > 0:
        reasonable = [
            it for it in items
            if not it.get("duration_min") or int(it["duration_min"]) <= max_duration_min
        ]
        if reasonable:
            return reasonable
        fallback_cap = int(min(min_dur * 1.6, min_dur + 420))
        graceful = [
            it for it in items
            if not it.get("duration_min") or int(it["duration_min"]) <= fallback_cap
        ]
        return graceful or items

    adaptive_cap = max(480, int(min(min_dur * 1.75, min_dur + 480)))
    reasonable = [
        it for it in items
        if not it.get("duration_min") or int(it["duration_min"]) <= adaptive_cap
    ]
    return reasonable or items


def fetch_flyai_fixed(
    origin_code: str,
    origin_name: str,
    dest_code: str,
    dest_name: str,
    depart_date: str,
    return_date: str = "",
    cabin: str = "economy",
    direct_only: bool = False,
    focus_flight: str = "",
    max_duration_min: int = 0,
) -> Optional[Dict[str, Any]]:
    """Fixed-date route search via Fliggy FlyAI CLI (IATA-first, route/date & duration validated)."""
    o_arg = origin_code.upper() if _is_iata_code(origin_code) else origin_name
    d_arg = dest_code.upper() if _is_iata_code(dest_code) else dest_name
    base_args = [
        "--origin",
        o_arg,
        "--destination",
        d_arg,
        "--dep-date",
        depart_date,
        "--sort-type",
        "3",
    ]
    if cabin and cabin != "economy":
        base_args += ["--seat-class-name", cabin]
    if return_date:
        base_args += ["--back-date", return_date]
    if direct_only:
        base_args += ["--journey-type", "1"]

    parse_kwargs = {
        "expected_origin_code": origin_code,
        "expected_origin_name": origin_name,
        "expected_dest_code": dest_code,
        "expected_dest_name": dest_name,
        "expected_depart_date": depart_date,
        "expected_return_date": return_date,
        "require_roundtrip": bool(return_date),
    }

    query_args = list(base_args)
    used_dur_flag = False
    if max_duration_min > 0:
        max_h = max(1, int(math.ceil(max_duration_min / 60.0)))
        query_args += ["--total-duration-hour", str(max_h)]
        used_dur_flag = True

    all_items = _parse_flyai_items(_run_flyai(query_args), **parse_kwargs)
    if not all_items and used_dur_flag:
        time.sleep(random.uniform(0.4, 0.8))
        all_items = _parse_flyai_items(_run_flyai(base_args), **parse_kwargs)

    focus_price = None
    focus_clean = (focus_flight or "").strip().upper()
    if focus_clean:
        time.sleep(random.uniform(0.45, 0.85))
        f_items = _parse_flyai_items(_run_flyai(base_args + ["--transport-no", focus_clean]), **parse_kwargs)
        if f_items:
            f_items.sort(key=lambda x: x["price"])
            focus_price = f_items[0]["price"]
            all_items.extend(f_items)
        else:
            matches = [
                it
                for it in all_items
                if focus_clean in (it.get("all_flight_nos") or [it["flight_no"].upper()])
            ]
            if matches:
                focus_price = min(it["price"] for it in matches)

    if direct_only:
        all_items = [it for it in all_items if it["is_direct"]]

    if not all_items:
        return None

    all_items = _filter_itineraries_by_duration(all_items, max_duration_min=max_duration_min)

    all_items.sort(key=lambda x: x["price"])
    best = all_items[0]
    direct_items = [it for it in all_items if it["is_direct"]]
    direct_min = min((it["price"] for it in direct_items), default=None)

    return {
        "price": best["price"],
        "direct_min": direct_min,
        "depart_date": depart_date,
        "return_date": return_date or best.get("return_date", ""),
        "depart_time": best["depart_time"],
        "arrive_time": best["arrive_time"],
        "duration_min": best["duration_min"],
        "is_direct": best["is_direct"],
        "airline": best["airline"],
        "flight_no": best["flight_no"],
        "focus_flight": focus_clean,
        "focus_price": focus_price,
        "source": "flyai_rt" if return_date else "flyai",
        "jump_url": best["jump_url"] or ctrip_web_url(origin_code, dest_code, depart_date, return_date),
    }


# ---------------------------------------------------------------------------
# Overseas Flight Data Source: Google Flights (Zero-Dependency Protobuf tfs)
# ---------------------------------------------------------------------------
def _pb_varint(n: int) -> bytes:
    out = bytearray()
    val = int(n)
    while True:
        b = val & 0x7F
        val >>= 7
        if val:
            out.append(b | 0x80)
        else:
            out.append(b)
            break
    return bytes(out)


def _pb_field_varint(field_num: int, val: int) -> bytes:
    return _pb_varint((field_num << 3) | 0) + _pb_varint(val)


def _pb_field_bytes(field_num: int, data: bytes) -> bytes:
    return _pb_varint((field_num << 3) | 2) + _pb_varint(len(data)) + data


def _build_google_flights_tfs(
    origin_code: str,
    dest_code: str,
    depart_date: str,
    return_date: str = "",
    cabin: str = "economy",
    direct_only: bool = False,
) -> str:
    """Encode Google Flights search parameters into URL-safe Base64 Protobuf `tfs`."""
    seat_map = {
        "economy": 1,
        "premium_economy": 2,
        "business": 3,
        "first": 4,
    }
    seat_val = seat_map.get((cabin or "economy").strip().lower(), 1)
    o = origin_code.strip().upper()
    d = dest_code.strip().upper()

    def _leg(dt_str: str, src: str, dst: str) -> bytes:
        msg = _pb_field_bytes(2, dt_str.encode("utf-8"))
        if direct_only:
            msg += _pb_field_varint(5, 0)  # max_stops = 0 (strictly nonstop)
        msg += _pb_field_bytes(13, _pb_field_bytes(2, src.encode("utf-8")))
        msg += _pb_field_bytes(14, _pb_field_bytes(2, dst.encode("utf-8")))
        return msg

    payload = _pb_field_varint(28, 2)
    payload += _pb_field_bytes(3, _leg(depart_date, o, d))
    if return_date:
        payload += _pb_field_bytes(3, _leg(return_date, d, o))
        trip_val = 1  # round-trip
    else:
        trip_val = 2  # one-way
    payload += _pb_field_varint(8, 1)  # 1 adult
    payload += _pb_field_varint(9, seat_val)
    payload += _pb_field_varint(19, trip_val)
    return base64.urlsafe_b64encode(payload).decode("ascii").rstrip("=")


def google_flights_web_url(
    origin_code: str,
    dest_code: str,
    depart_date: str,
    return_date: str = "",
    cabin: str = "economy",
    direct_only: bool = False,
) -> str:
    tfs = _build_google_flights_tfs(
        origin_code, dest_code, depart_date, return_date, cabin=cabin, direct_only=direct_only
    )
    return f"https://www.google.com/travel/flights/search?tfs={tfs}&hl=zh-CN&curr=CNY"


def _fmt_gf_hm(arr: Any) -> str:
    if not isinstance(arr, list) or not arr:
        return ""
    try:
        h = int(arr[0]) if len(arr) >= 1 and arr[0] is not None else 0
        m = int(arr[1]) if len(arr) >= 2 and arr[1] is not None else 0
        if 0 <= h <= 23 and 0 <= m <= 59:
            return f"{h:02d}:{m:02d}"
    except (TypeError, ValueError):
        pass
    return ""


def _gf_endpoint_matches(expected_code: str, actual_ap_code: str) -> bool:
    exp = (expected_code or "").strip().upper()
    act = (actual_ap_code or "").strip().upper()
    if not exp or not act:
        return True
    if exp == act:
        return True
    exp_city = normalize_city(exp)[0]
    act_city = normalize_city(act)[0]
    return exp_city == act_city or act_city == exp or exp_city == act


def fetch_google_flights_fixed(
    origin_code: str,
    dest_code: str,
    depart_date: str,
    return_date: str = "",
    cabin: str = "economy",
    direct_only: bool = False,
    focus_flight: str = "",
    max_duration_min: int = 0,
    timeout: int = 20,
) -> Optional[Dict[str, Any]]:
    """
    Zero-dependency Google Flights live price fetcher (CNY, global coverage including
    Americas/Africa/Europe/Oceania & overseas LCCs).
    """
    if not _is_iata_code(origin_code) or not _is_iata_code(dest_code) or not depart_date:
        return None

    url = google_flights_web_url(
        origin_code,
        dest_code,
        depart_date,
        return_date,
        cabin=cabin,
        direct_only=direct_only,
    )
    html = curl_text(
        url,
        headers={
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8",
            "Cookie": "CONSENT=YES+cb.20210720-07-p0.en+FX+410",
        },
        timeout=timeout,
        prefer_system_proxy=True,
        retries=2,
    )
    if not html:
        return None

    m = re.search(r"AF_initDataCallback\(\{key:\s*'ds:1'[^}]*?data:", html)
    if not m:
        return None
    try:
        data, _ = json.JSONDecoder().raw_decode(html, m.end())
    except Exception:
        return None
    if not isinstance(data, list):
        return None

    best_group = (
        data[2][0]
        if len(data) > 2 and isinstance(data[2], list) and data[2] and isinstance(data[2][0], list)
        else []
    )
    other_group = (
        data[3][0]
        if len(data) > 3 and isinstance(data[3], list) and data[3] and isinstance(data[3][0], list)
        else []
    )
    raw_entries = best_group + other_group
    if not raw_entries:
        return None

    # Optional Google Flights typical price range [low, high] from price insights block
    gf_typical_range: Optional[Tuple[float, float]] = None
    try:
        if len(data) > 5 and isinstance(data[5], list) and len(data[5]) >= 6:
            lo_node, hi_node = data[5][4], data[5][5]
            if (
                isinstance(lo_node, list)
                and len(lo_node) >= 2
                and isinstance(hi_node, list)
                and len(hi_node) >= 2
                and lo_node[1] is not None
                and hi_node[1] is not None
            ):
                lo_v, hi_v = float(lo_node[1]), float(hi_node[1])
                if 0 < lo_v < hi_v:
                    gf_typical_range = (lo_v, hi_v)
    except Exception:
        gf_typical_range = None

    parsed: List[Dict[str, Any]] = []
    for entry in raw_entries:
        try:
            if not isinstance(entry, list) or len(entry) < 2:
                continue
            leg, pinfo = entry[0], entry[1]
            if not isinstance(leg, list) or len(leg) < 10 or not isinstance(pinfo, list) or not pinfo:
                continue
            if not isinstance(pinfo[0], list) or len(pinfo[0]) < 2 or pinfo[0][1] is None:
                continue
            price = float(pinfo[0][1])
            if price <= 0:
                continue

            dep_ap = str(leg[3] or "").upper()
            arr_ap = str(leg[6] or "").upper()
            if not _gf_endpoint_matches(origin_code, dep_ap) or not _gf_endpoint_matches(dest_code, arr_ap):
                continue

            segs = leg[2] if isinstance(leg[2], list) else []
            if not segs:
                continue
            is_direct = (len(segs) == 1)
            if direct_only and not is_direct:
                continue

            dur = int(leg[9] or 0)
            airlines = leg[1] if isinstance(leg[1], list) else []
            airline_str = "/".join(str(a) for a in airlines[:2] if a)
            all_fns: List[str] = []
            for s in segs:
                if isinstance(s, list) and len(s) > 22 and isinstance(s[22], list) and len(s[22]) >= 2:
                    cc_code = str(s[22][0] or "").strip().upper()
                    num_code = str(s[22][1] or "").strip().upper()
                    if cc_code and num_code:
                        all_fns.append(f"{cc_code}{num_code}")
            flight_no = all_fns[0] if all_fns else ""

            parsed.append(
                {
                    "price": price,
                    "depart_date": depart_date,
                    "return_date": return_date,
                    "depart_time": _fmt_gf_hm(leg[5]),
                    "arrive_time": _fmt_gf_hm(leg[8]),
                    "duration_min": dur,
                    "is_direct": is_direct,
                    "airline": airline_str,
                    "flight_no": flight_no,
                    "all_flight_nos": all_fns,
                }
            )
        except Exception:
            continue

    if not parsed:
        return None

    focus_price = None
    focus_clean = (focus_flight or "").strip().upper()
    if focus_clean:
        f_matches = [
            it for it in parsed
            if focus_clean in (it.get("all_flight_nos") or [it["flight_no"].upper()])
        ]
        if f_matches:
            focus_price = min(it["price"] for it in f_matches)

    parsed = _filter_itineraries_by_duration(parsed, max_duration_min=max_duration_min)
    parsed.sort(key=lambda x: (x["price"], x["duration_min"] or 99999))
    best = parsed[0]
    direct_items = [it for it in parsed if it["is_direct"]]
    direct_min = min((it["price"] for it in direct_items), default=None)

    return {
        "price": best["price"],
        "direct_min": direct_min,
        "depart_date": depart_date,
        "return_date": return_date,
        "depart_time": best["depart_time"],
        "arrive_time": best["arrive_time"],
        "duration_min": best["duration_min"],
        "is_direct": best["is_direct"],
        "airline": best["airline"],
        "flight_no": best["flight_no"],
        "focus_flight": focus_clean,
        "focus_price": focus_price,
        "source": "google_flights_rt" if return_date else "google_flights",
        "jump_url": url,
        "gf_typical_range": gf_typical_range,
    }


def fetch_google_flights_explore(
    origin_code: str,
    dest_code: str,
    start_date: str,
    end_date: str,
    trip_type: str = "roundtrip",
    stay_min: int = 3,
    stay_max: int = 7,
    hint_depart_date: str = "",
    hint_return_date: str = "",
    max_duration_min: int = 0,
) -> Optional[Dict[str, Any]]:
    """
    Lightweight Google Flights explore helper for overseas routes:
      - If `hint_depart_date` is provided (cross-checking a Ctrip date on an overseas route),
        checks that exact date pair in 1 fast request.
      - Otherwise (fallback when Ctrip has no data at all), probes 2 spaced dates in the window.
    """
    candidates: List[Tuple[str, str]] = []
    is_rt = (trip_type == "roundtrip")
    if hint_depart_date:
        candidates.append((hint_depart_date, hint_return_date if is_rt else ""))
    else:
        try:
            d0 = date.fromisoformat(start_date)
            d1 = date.fromisoformat(end_date)
            span = max(1, (d1 - d0).days)
            stay_days = max(1, (stay_min + stay_max) // 2 - 1) if is_rt else 0
            offsets = sorted({min(span, max(2, span // 3)), min(span, max(5, (span * 2) // 3))})
            for off in offsets[:2]:
                dep = (d0 + timedelta(days=off)).isoformat()
                ret = (d0 + timedelta(days=off + stay_days)).isoformat() if is_rt else ""
                candidates.append((dep, ret))
        except ValueError:
            return None

    hits: List[Dict[str, Any]] = []
    for idx, (dep, ret) in enumerate(candidates):
        if idx > 0:
            time.sleep(random.uniform(0.6, 1.2))
        res = fetch_google_flights_fixed(
            origin_code=origin_code,
            dest_code=dest_code,
            depart_date=dep,
            return_date=ret,
            max_duration_min=max_duration_min,
            timeout=18,
        )
        if res and res.get("price"):
            res["source"] = "google_flights_explore_rt" if is_rt else "google_flights_explore"
            hits.append(res)

    if not hits:
        return None
    hits.sort(key=lambda x: x["price"])
    best = hits[0]
    best["alt_dates"] = [
        {"depart_date": h["depart_date"], "return_date": h["return_date"], "price": h["price"]}
        for h in hits[:3]
    ]
    return best


def _build_provider_quotes(hits: List[Dict[str, Any]], use_focus: bool = False) -> List[Dict[str, Any]]:
    """Build compact deduplicated per-provider comparison array sorted cheapest-first."""
    by_prov: Dict[str, Dict[str, Any]] = {}
    for h in hits:
        raw_p = h.get("price")
        fp = h.get("focus_price")
        eff = float(fp) if (use_focus and fp is not None) else (float(raw_p) if raw_p is not None else None)
        if eff is None or eff <= 0:
            continue
        src = str(h.get("source") or "")
        prov = _source_provider(src)
        if not prov:
            continue
        prev = by_prov.get(prov)
        if prev is None or eff < prev["price"]:
            by_prov[prov] = {
                "provider": prov,
                "label": _provider_label(prov),
                "price": round(eff, 1),
                "is_direct": h.get("is_direct"),
                "duration_min": int(h.get("duration_min") or 0),
                "airline": str(h.get("airline") or ""),
                "flight_no": str(h.get("flight_no") or ""),
                "source": src,
                "jump_url": str(h.get("jump_url") or ""),
            }
    return sorted(by_prov.values(), key=lambda x: x["price"])


def _fetch_fixed_multisource(
    origin_code: str,
    origin_name: str,
    dest_code: str,
    dest_name: str,
    depart_date: str,
    return_date: str = "",
    trip_type: str = "roundtrip",
    cabin: str = "economy",
    direct_only: bool = False,
    focus_flight: str = "",
    max_duration_min: int = 0,
) -> List[Dict[str, Any]]:
    """
    Parallel multi-source fixed-date price comparison across distinct providers:
      - Domestic CN routes         : FlyAI + Ctrip (unless direct_only/focus_flight)
      - Greater China <-> Overseas : FlyAI + Google Flights + Ctrip
      - Pure overseas routes       : Google Flights + Ctrip (FlyAI fallback only if Google fails)
    All responding providers are returned so each writes its own anti-jitter ledger row.
    """
    is_dom = _is_domestic_cn_route(origin_code, dest_code)
    is_overseas = _is_overseas_route(origin_code, dest_code)
    can_use_ctrip = (not direct_only) and (not bool((focus_flight or "").strip()))

    def _run_ctrip() -> Optional[Dict[str, Any]]:
        fb = fetch_ctrip_fuzzy_batch(
            origin_code,
            origin_name,
            [{"code": dest_code, "name": dest_name}],
            depart_date,
            depart_date,
            trip_type=trip_type,
            exact_return_date=return_date,
        ).get(dest_code)
        if not fb or not fb.get("price"):
            return None
        return {
            "price": float(fb["price"]),
            "direct_min": None,
            "depart_date": depart_date,
            "return_date": return_date,
            "depart_time": "",
            "arrive_time": "",
            "duration_min": 0,
            "is_direct": None,
            "airline": "",
            "flight_no": "",
            "focus_flight": (focus_flight or "").strip().upper(),
            "focus_price": None,
            "source": "ctrip_fuzzy_rt_fallback" if return_date else "ctrip_fuzzy_fallback",
            "jump_url": fb["jump_url"],
        }

    def _run_flyai_provider() -> Optional[Dict[str, Any]]:
        return fetch_flyai_fixed(
            origin_code=origin_code,
            origin_name=origin_name,
            dest_code=dest_code,
            dest_name=dest_name,
            depart_date=depart_date,
            return_date=return_date,
            cabin=cabin,
            direct_only=direct_only,
            focus_flight=focus_flight,
            max_duration_min=max_duration_min,
        )

    def _run_google_provider() -> Optional[Dict[str, Any]]:
        return fetch_google_flights_fixed(
            origin_code=origin_code,
            dest_code=dest_code,
            depart_date=depart_date,
            return_date=return_date,
            cabin=cabin,
            direct_only=direct_only,
            focus_flight=focus_flight,
            max_duration_min=max_duration_min,
        )

    tasks: List[Tuple[str, Any]] = []
    if not is_overseas:
        tasks.append(("flyai", _run_flyai_provider))
    if not is_dom:
        tasks.append(("google", _run_google_provider))
    if can_use_ctrip:
        tasks.append(("ctrip", _run_ctrip))

    hits: List[Dict[str, Any]] = []
    got_google = False
    with ThreadPoolExecutor(max_workers=max(1, len(tasks))) as pool:
        fut_map = {pool.submit(fn): name for name, fn in tasks}
        for fut in as_completed(fut_map):
            name = fut_map[fut]
            try:
                res = fut.result()
            except Exception:
                res = None
            if res and res.get("price"):
                if name == "google":
                    got_google = True
                hits.append(res)

    # For pure overseas routes, only query FlyAI as a last-resort fallback when Google returned nothing
    if is_overseas and not got_google:
        try:
            fb_fly = _run_flyai_provider()
            if fb_fly and fb_fly.get("price"):
                hits.append(fb_fly)
        except Exception:
            pass

    # Last-resort lightweight fallback: stitch Ctrip one-way outbound + return for cold RT routes
    if not hits and can_use_ctrip and return_date:
        try:
            ow_pair = fetch_ctrip_fuzzy_ow_pair(
                origin_code=origin_code,
                origin_name=origin_name,
                dest_code=dest_code,
                dest_name=dest_name,
                start_date=depart_date,
                end_date=depart_date,
                exact_return_date=return_date,
            )
            if ow_pair and ow_pair.get("price"):
                hits.append(
                    {
                        "price": float(ow_pair["price"]),
                        "direct_min": None,
                        "depart_date": depart_date,
                        "return_date": return_date,
                        "depart_time": "",
                        "arrive_time": "",
                        "duration_min": 0,
                        "is_direct": None,
                        "airline": "",
                        "flight_no": "",
                        "focus_flight": (focus_flight or "").strip().upper(),
                        "focus_price": None,
                        "source": "ctrip_fuzzy_ow_pair",
                        "jump_url": ow_pair["jump_url"],
                    }
                )
        except Exception:
            pass

    use_focus = bool((focus_flight or "").strip())

    def _rank_key(h: Dict[str, Any]) -> Tuple[float, int]:
        eff = float(h["focus_price"]) if (use_focus and h.get("focus_price") is not None) else float(h["price"])
        # On exact price tie, prefer richer real-time sources (FlyAI / Google) over Ctrip fuzzy cache
        richness = 0 if _source_provider(str(h.get("source") or "")) in ("flyai", "google") else 1
        return (eff, richness)

    hits.sort(key=_rank_key)
    return hits


# ---------------------------------------------------------------------------
# Same-Date Bargain Discovery Engine (Dual-Criteria: Cheap Cap + Cycle Drop)
# ---------------------------------------------------------------------------
def _extract_fixed_date_windows(
    cfg: Dict[str, Any], today_str: str
) -> Tuple[List[Dict[str, str]], set]:
    """
    Extract deduplicated, non-expired (depart_date, return_date, trip_type) pairs
    and the set of already-tracked destination city codes from cfg["fixed"]["routes"].
    """
    fix_cfg = cfg.get("fixed") or {}
    raw_routes = fix_cfg.get("routes") or []
    default_fix_trip = str(fix_cfg.get("default_trip_type") or "roundtrip")
    default_stay_days = max(1, min(30, int(fix_cfg.get("default_stay_days", 4))))

    windows: List[Dict[str, str]] = []
    seen_windows = set()
    tracked_dests = set()

    for rt in raw_routes:
        d_code, _, _ = normalize_city(rt.get("to") or rt.get("to_name") or "")
        if d_code:
            tracked_dests.add(d_code)

        dep_date = str(rt.get("date") or "").strip()
        if not dep_date or dep_date < today_str:
            continue

        raw_ret = str(rt.get("return_date") or "").strip()
        rt_trip_type = str(rt.get("trip_type") or ("roundtrip" if raw_ret else default_fix_trip))
        if rt_trip_type not in ("roundtrip", "oneway"):
            rt_trip_type = "roundtrip"

        ret_date = raw_ret
        if rt_trip_type == "roundtrip" and not ret_date:
            try:
                ret_date = (date.fromisoformat(dep_date) + timedelta(days=default_stay_days)).isoformat()
            except ValueError:
                ret_date = ""
        elif rt_trip_type == "oneway":
            ret_date = ""

        wkey = (dep_date, ret_date, rt_trip_type)
        if wkey not in seen_windows:
            seen_windows.add(wkey)
            windows.append(
                {
                    "depart_date": dep_date,
                    "return_date": ret_date,
                    "trip_type": rt_trip_type,
                }
            )

    return windows, tracked_dests


def _classify_bargain_candidate(
    cand: Dict[str, Any],
    baseline: Optional[Dict[str, Any]],
    max_price_intl: float,
    max_price_domestic: float,
    min_discount_pct: float,
) -> Dict[str, Any]:
    """Attach 180-day cycle stats and dual-criteria bargain classification to a candidate."""
    price = float(cand["price"])
    is_intl = bool(cand.get("is_intl", True))
    is_rt = (cand.get("trip_type") == "roundtrip")

    budget_cap = float(max_price_intl if is_intl else max_price_domestic)
    if not is_rt:
        budget_cap = round(budget_cap * 0.55, 1)

    cycle_avg: Optional[float] = None
    cycle_min: Optional[float] = None
    cycle_max: Optional[float] = None
    cycle_diff_pct: Optional[float] = None

    if baseline and baseline.get("avg_price"):
        cycle_avg = float(baseline["avg_price"])
        cycle_min = float(baseline["min_price"]) if baseline.get("min_price") is not None else None
        cycle_max = float(baseline["max_price"]) if baseline.get("max_price") is not None else None
        # Domestic Chinese routes often show full-Y fares 3-6 months out before discount buckets open;
        # when max >= 2.5x min on a domestic route, use near-term / lower-half median to avoid fake -70% drops.
        if (
            not is_intl
            and cycle_min is not None
            and cycle_max is not None
            and cycle_min > 0
            and cycle_max >= cycle_min * 2.5
        ):
            prices_sorted = sorted(float(p) for p in (baseline.get("prices") or []) if p and float(p) > 0)
            if len(prices_sorted) >= 3:
                near_slice = prices_sorted[: max(3, len(prices_sorted) // 2)]
                med = _percentile(near_slice, 0.5)
                if med and med > 0:
                    cycle_avg = round(med, 1)
        if cycle_avg > 0:
            cycle_diff_pct = round(((price - cycle_avg) / cycle_avg) * 100.0, 1)

    is_cheap = price <= budget_cap
    is_drop = bool(
        cycle_diff_pct is not None
        and (
            cycle_diff_pct <= -abs(min_discount_pct)
            or (cycle_min is not None and price <= cycle_min * 1.02 and cycle_diff_pct <= -12.0)
        )
    )

    if is_cheap and is_drop:
        kind, tag = "both", "神价"
    elif is_drop:
        kind, tag = "drop", "暴跌"
    elif is_cheap:
        kind, tag = "cheap", "白菜价"
    else:
        kind, tag = "lowest", "同期低价"

    out = dict(cand)
    out.update(
        {
            "budget_cap": budget_cap,
            "cycle_avg": cycle_avg,
            "cycle_min": cycle_min,
            "cycle_max": cycle_max,
            "cycle_diff_pct": cycle_diff_pct,
            "is_cheap": is_cheap,
            "is_drop": is_drop,
            "bargain_kind": kind,
            "bargain_tag": tag,
        }
    )
    return out


def _select_dual_criteria_bargains(
    scored: List[Dict[str, Any]], max_items: int
) -> List[Dict[str, Any]]:
    """
    Pick up to max_items deals per origin, balancing BOTH criteria:
      1. `both` (cheap + steep cycle drop) always comes first.
      2. Ensure representation of top `drop` (biggest % below 180d avg) AND top `cheap`
         (lowest absolute price, gently avoiding heavily inflated +25% routes when better ones exist).
      3. Fill remaining slots by value score, falling back to `lowest` if peak season.
    """
    if not scored or max_items <= 0:
        return []

    def _drop_sort_key(x: Dict[str, Any]) -> Tuple[float, float]:
        diff = x["cycle_diff_pct"] if x.get("cycle_diff_pct") is not None else 0.0
        return (diff, float(x["price"]))

    def _cheap_sort_key(x: Dict[str, Any]) -> Tuple[int, float, float]:
        diff = x.get("cycle_diff_pct")
        # Prefer cheap fares that are not heavily inflated over their own 180d average
        inflated = 1 if (diff is not None and diff > 20.0) else 0
        diff_tie = diff if diff is not None else 0.0
        return (inflated, float(x["price"]), diff_tie)

    both_list = sorted([x for x in scored if x["bargain_kind"] == "both"], key=_drop_sort_key)
    drop_list = sorted([x for x in scored if x["bargain_kind"] == "drop"], key=_drop_sort_key)
    cheap_list = sorted([x for x in scored if x["bargain_kind"] == "cheap"], key=_cheap_sort_key)
    lowest_list = sorted(
        [x for x in scored if x["bargain_kind"] == "lowest"],
        key=lambda x: (
            x["cycle_diff_pct"] if x.get("cycle_diff_pct") is not None else 999.0,
            float(x["price"]),
        ),
    )

    picked: List[Dict[str, Any]] = []
    used_codes = set()

    def _take(item: Dict[str, Any]) -> bool:
        code = item["to"]
        if code in used_codes or len(picked) >= max_items:
            return False
        used_codes.add(code)
        picked.append(item)
        return True

    # 1. Both-criteria steals first
    for it in both_list:
        _take(it)

    # 2. Guarantee at least one pure `drop` and one pure `cheap` if slots remain
    if len(picked) < max_items and drop_list:
        _take(drop_list[0])
    if len(picked) < max_items and cheap_list:
        _take(cheap_list[0])

    # 3. Interleave remaining drop & cheap candidates
    di, ci = 0, 0
    while len(picked) < max_items and (di < len(drop_list) or ci < len(cheap_list)):
        if di < len(drop_list):
            _take(drop_list[di])
            di += 1
        if len(picked) >= max_items:
            break
        if ci < len(cheap_list):
            _take(cheap_list[ci])
            ci += 1

    # 4. Peak-season graceful fallback: show up to min(max_items, 2) lowest-value options
    fallback_target = min(max_items, 2)
    if len(picked) < fallback_target:
        # Sort fallback primarily by price, preferring smaller markup
        lowest_by_price = sorted(
            lowest_list,
            key=lambda x: (
                0 if (x.get("cycle_diff_pct") is not None and x["cycle_diff_pct"] <= 10.0) else 1,
                float(x["price"]),
            ),
        )
        for it in lowest_by_price:
            if len(picked) >= fallback_target:
                break
            _take(it)

    return picked


def discover_fixed_date_bargains(
    conn: sqlite3.Connection,
    cfg: Dict[str, Any],
    origins: List[Dict[str, Any]],
    today_str: str,
    now_iso: str,
) -> Dict[str, Any]:
    """
    Discover same-date bargain flights for each active origin matching the exact
    depart/return dates configured in `fixed.routes`.
    """
    barg_cfg = cfg.get("bargains") or {}
    enabled = bool(barg_cfg.get("enabled", True))
    scope = str(barg_cfg.get("scope") or "intl")
    if scope not in ("intl", "all", "domestic"):
        scope = "intl"
    max_items = max(1, min(6, int(barg_cfg.get("max_items", 3))))
    max_price_intl = float(barg_cfg.get("max_price_intl", 1600))
    max_price_domestic = float(barg_cfg.get("max_price_domestic", 650))
    min_discount_pct = max(5.0, min(70.0, float(barg_cfg.get("min_discount_pct", 20.0))))
    verify_flyai = bool(barg_cfg.get("verify_flyai", False))
    max_duration_min = max(0, int(barg_cfg.get("max_duration_min", 720)))

    date_windows, tracked_dests = _extract_fixed_date_windows(cfg, today_str)
    exclude_set = set(tracked_dests)
    for raw_ex in barg_cfg.get("exclude_cities") or []:
        if str(raw_ex).strip():
            exclude_set.add(normalize_city(str(raw_ex))[0])

    base_payload: Dict[str, Any] = {
        "enabled": enabled,
        "scope": scope,
        "max_items": max_items,
        "max_price_intl": max_price_intl,
        "max_price_domestic": max_price_domestic,
        "min_discount_pct": min_discount_pct,
        "verify_flyai": verify_flyai,
        "date_windows": date_windows,
        "updated_at": now_iso,
        "by_origin": {o["code"]: [] for o in origins},
    }

    if not enabled or not date_windows or not origins:
        return base_payload

    # Stage 1: Broad Ctrip country-level scan across all (origin, fixed_date_window) pairs
    scan_tasks: List[Tuple[Dict[str, Any], Dict[str, str]]] = [
        (o, w) for o in origins for w in date_windows
    ]
    raw_by_origin: Dict[str, Dict[str, Dict[str, Any]]] = {o["code"]: {} for o in origins}

    def _scan_one(task: Tuple[Dict[str, Any], Dict[str, str]]) -> Tuple[str, List[Dict[str, Any]]]:
        o, w = task
        hits = fetch_ctrip_country_deals(
            origin_code=o["code"],
            origin_name=o["name"],
            depart_date=w["depart_date"],
            return_date=w["return_date"],
            trip_type=w["trip_type"],
            scope=scope,
            timeout=18,
        )
        return o["code"], hits

    with ThreadPoolExecutor(max_workers=min(4, max(1, len(scan_tasks)))) as pool:
        futs = [pool.submit(_scan_one, t) for t in scan_tasks]
        for fut in as_completed(futs):
            try:
                o_code, hits = fut.result()
            except Exception:
                continue
            city_map = raw_by_origin[o_code]
            for h in hits:
                d_code = h["to"]
                if d_code in exclude_set or d_code == o_code:
                    continue
                prev = city_map.get(d_code)
                if prev is None or h["price"] < prev["price"]:
                    city_map[d_code] = h

    # Stage 2: Build top-28 evaluation pool per origin (cheap + best price/km for long-haul steals)
    exp_cfg = cfg.get("explore") or {}
    base_stay_min = max(2, min(30, int(exp_cfg.get("stay_min_days", 3))))
    base_stay_max = max(base_stay_min, min(30, int(exp_cfg.get("stay_max_days", 7))))

    pool_by_origin: Dict[str, List[Dict[str, Any]]] = {}
    baselines_by_trip: Dict[str, Dict[str, Dict[str, Any]]] = {}

    for o in origins:
        o_code = o["code"]
        all_cands = list((raw_by_origin.get(o_code) or {}).values())
        if not all_cands:
            pool_by_origin[o_code] = []
            continue

        by_price = sorted(all_cands, key=lambda x: x["price"])
        chosen: List[Dict[str, Any]] = []
        chosen_codes = set()
        for c in by_price[:16]:
            chosen.append(c)
            chosen_codes.add(c["to"])

        # Add up to 12 mid/long-haul value-per-km candidates so distant drops aren't missed
        long_haul = [
            c for c in all_cands
            if c["to"] not in chosen_codes and float(c.get("distance_km") or 0.0) >= 1500.0
        ]
        long_haul.sort(key=lambda x: float(x["price"]) / max(float(x.get("distance_km") or 1500.0), 500.0))
        for c in long_haul[:12]:
            chosen.append(c)
            chosen_codes.add(c["to"])

        pool_by_origin[o_code] = chosen

        # Group by trip_type to batch 180-day cycle baselines (24h cached in SQLite)
        dests_by_tt: Dict[str, List[Dict[str, Any]]] = {}
        for c in chosen:
            dests_by_tt.setdefault(c["trip_type"], []).append(
                {"code": c["to"], "name": c["to_name"], "domestic": not c["is_intl"]}
            )
        for tt, dest_entries in dests_by_tt.items():
            bm = ensure_cycle_baselines(
                conn,
                origins=[o],
                dest_entries=dest_entries,
                trip_type=tt,
                stay_min=base_stay_min,
                stay_max=base_stay_max,
                ttl_hours=24.0,
            )
            baselines_by_trip.setdefault(tt, {}).update(bm)

    # Stage 3: Score, select dual-criteria winners, and optionally verify (FlyAI for Greater China, Google for pure overseas)
    flyai_consecutive_fails = 0
    flyai_disabled = not verify_flyai
    gf_consecutive_fails = 0
    gf_disabled = not verify_flyai

    for o in origins:
        o_code = o["code"]
        o_name = o["name"]
        pool_cands = pool_by_origin.get(o_code) or []
        if not pool_cands:
            base_payload["by_origin"][o_code] = []
            continue

        scored: List[Dict[str, Any]] = []
        for c in pool_cands:
            bkey = f"{o_code}-{c['to']}-{c['trip_type']}"
            cb = (baselines_by_trip.get(c["trip_type"]) or {}).get(bkey)
            scored.append(
                _classify_bargain_candidate(
                    c,
                    cb,
                    max_price_intl=max_price_intl,
                    max_price_domestic=max_price_domestic,
                    min_discount_pct=min_discount_pct,
                )
            )

        # Shortlist max_items + 2 if live verification is enabled so demoted stale fares can be replaced
        shortlist_n = max_items + (2 if (not flyai_disabled or not gf_disabled) else 0)
        shortlist = _select_dual_criteria_bargains(scored, shortlist_n)

        verified_list: List[Dict[str, Any]] = []
        for item in shortlist:
            entry = dict(item)
            entry.setdefault("verified", False)
            entry.setdefault("is_direct", None)
            entry.setdefault("airline", "")
            entry.setdefault("flight_no", "")
            entry.setdefault("depart_time", "")
            entry.setdefault("duration_min", 0)

            use_gf_verify = _is_overseas_route(o_code, entry["to"])
            if use_gf_verify and not gf_disabled:
                time.sleep(random.uniform(0.6, 1.2))
                gv = fetch_google_flights_fixed(
                    origin_code=o_code,
                    dest_code=entry["to"],
                    depart_date=entry["depart_date"],
                    return_date=entry["return_date"],
                    max_duration_min=max_duration_min,
                    timeout=18,
                )
                if gv and gv.get("price"):
                    gf_consecutive_fails = 0
                    bkey = f"{o_code}-{entry['to']}-{entry['trip_type']}"
                    cb = (baselines_by_trip.get(entry["trip_type"]) or {}).get(bkey)
                    entry["price"] = float(gv["price"])
                    entry["verified"] = True
                    entry["is_direct"] = gv.get("is_direct")
                    entry["airline"] = gv.get("airline") or ""
                    entry["flight_no"] = gv.get("flight_no") or ""
                    entry["depart_time"] = gv.get("depart_time") or ""
                    entry["duration_min"] = int(gv.get("duration_min") or 0)
                    entry["source"] = "google_bargain_rt" if entry["return_date"] else "google_bargain"
                    if gv.get("jump_url"):
                        entry["jump_url"] = gv["jump_url"]
                    entry = _classify_bargain_candidate(
                        entry,
                        cb,
                        max_price_intl=max_price_intl,
                        max_price_domestic=max_price_domestic,
                        min_discount_pct=min_discount_pct,
                    )
                else:
                    gf_consecutive_fails += 1
                    if gf_consecutive_fails >= 2:
                        gf_disabled = True
            elif (not use_gf_verify) and not flyai_disabled:
                time.sleep(random.uniform(0.45, 0.9))
                fv = fetch_flyai_fixed(
                    origin_code=o_code,
                    origin_name=o_name,
                    dest_code=entry["to"],
                    dest_name=entry["to_name"],
                    depart_date=entry["depart_date"],
                    return_date=entry["return_date"],
                    max_duration_min=max_duration_min,
                )
                if fv and fv.get("price"):
                    flyai_consecutive_fails = 0
                    bkey = f"{o_code}-{entry['to']}-{entry['trip_type']}"
                    cb = (baselines_by_trip.get(entry["trip_type"]) or {}).get(bkey)
                    entry["price"] = float(fv["price"])
                    entry["verified"] = True
                    entry["is_direct"] = fv.get("is_direct")
                    entry["airline"] = fv.get("airline") or ""
                    entry["flight_no"] = fv.get("flight_no") or ""
                    entry["depart_time"] = fv.get("depart_time") or ""
                    entry["duration_min"] = int(fv.get("duration_min") or 0)
                    entry["source"] = "flyai_bargain_rt" if entry["return_date"] else "flyai_bargain"
                    if fv.get("jump_url"):
                        entry["jump_url"] = fv["jump_url"]
                    entry = _classify_bargain_candidate(
                        entry,
                        cb,
                        max_price_intl=max_price_intl,
                        max_price_domestic=max_price_domestic,
                        min_discount_pct=min_discount_pct,
                    )
                else:
                    flyai_consecutive_fails += 1
                    if flyai_consecutive_fails >= 2:
                        flyai_disabled = True

            verified_list.append(entry)

        final_items = _select_dual_criteria_bargains(verified_list, max_items)
        compact: List[Dict[str, Any]] = []
        for it in final_items:
            deal_id = f"{o_code}-{it['to']}-{it['depart_date']}-{it['return_date'] or 'ow'}"
            compact.append(
                {
                    "id": deal_id,
                    "origin": o_code,
                    "origin_name": o_name,
                    "to": it["to"],
                    "to_name": it["to_name"],
                    "country": it.get("country") or "",
                    "is_intl": bool(it.get("is_intl", True)),
                    "depart_date": it["depart_date"],
                    "return_date": it["return_date"],
                    "trip_type": it["trip_type"],
                    "price": round(float(it["price"]), 1),
                    "bargain_kind": it["bargain_kind"],
                    "bargain_tag": it["bargain_tag"],
                    "cycle_avg": it.get("cycle_avg"),
                    "cycle_min": it.get("cycle_min"),
                    "cycle_max": it.get("cycle_max"),
                    "cycle_diff_pct": it.get("cycle_diff_pct"),
                    "distance_km": it.get("distance_km") or 0.0,
                    "verified": bool(it.get("verified", False)),
                    "is_direct": it.get("is_direct"),
                    "airline": it.get("airline") or "",
                    "flight_no": it.get("flight_no") or "",
                    "depart_time": it.get("depart_time") or "",
                    "duration_min": int(it.get("duration_min") or 0),
                    "source": it.get("source") or "",
                    "jump_url": it.get("jump_url") or "",
                }
            )
        base_payload["by_origin"][o_code] = compact

    return base_payload


# ---------------------------------------------------------------------------
# Orchestration & Snapshot Builder (Multi-Origin + Round-Trip)
# ---------------------------------------------------------------------------
def load_previous_latest() -> Dict[str, Any]:
    if not LATEST_PATH.exists():
        return {}
    try:
        with open(LATEST_PATH, "r", encoding="utf-8") as f:
            return json.load(f)
    except Exception:
        return {}


def _is_mode_due(updated_at_iso: str, interval_hours: float, grace_minutes: float = 5.0) -> bool:
    if not updated_at_iso:
        return True
    try:
        dt = datetime.fromisoformat(updated_at_iso)
    except ValueError:
        return True
    elapsed = (datetime.now() - dt).total_seconds()
    threshold = max(300.0, interval_hours * 3600.0 - grace_minutes * 60.0)
    return elapsed >= threshold


def _origin_codes_from_latest(latest: Dict[str, Any]) -> List[str]:
    origins = latest.get("origins")
    if isinstance(origins, list) and origins:
        return [str(o.get("code") or "").upper() for o in origins if o.get("code")]
    code = (latest.get("origin") or {}).get("code")
    return [str(code).upper()] if code else []


def run_fetch(mode: str = "all", notify: bool = False, if_due: bool = False) -> Dict[str, Any]:
    with fetch_lock():
        return _run_fetch_locked(mode=mode, notify=notify, if_due=if_due)


def _run_fetch_locked(mode: str = "all", notify: bool = False, if_due: bool = False) -> Dict[str, Any]:
    cfg = load_config()
    prev_latest = load_previous_latest()
    origins = active_origins(cfg)
    primary = origins[0]
    origin_code = primary["code"]
    origin_name = primary["name"]
    origin_source = primary["source"]
    origin_domestic = bool(primary["domestic"])

    active_codes = [o["code"] for o in origins]
    prev_codes = _origin_codes_from_latest(prev_latest)
    prev_same_origins = (prev_codes == active_codes)

    exp_cfg = cfg.get("explore") or {}
    fix_cfg = cfg.get("fixed") or {}
    exp_interval = float(exp_cfg.get("interval_hours", 4.0))
    fix_interval = float(fix_cfg.get("interval_hours", 1.5))

    run_explore = mode in ("all", "explore")
    run_fixed = mode in ("all", "fixed")
    run_bargains = mode in ("all", "fixed", "bargains")

    if if_due and prev_same_origins:
        if run_explore:
            run_explore = _is_mode_due(
                str((prev_latest.get("explore") or {}).get("updated_at") or ""),
                exp_interval,
            )
        if run_fixed:
            run_fixed = _is_mode_due(
                str((prev_latest.get("fixed") or {}).get("updated_at") or ""),
                fix_interval,
            )
        if run_bargains:
            prev_barg = prev_latest.get("bargains") or {}
            run_bargains = run_fixed or _is_mode_due(
                str(prev_barg.get("updated_at") or ""),
                fix_interval,
            )
        if not run_explore and not run_fixed and not run_bargains:
            return prev_latest

    conn = open_db()
    now_iso = datetime.now().isoformat(timespec="seconds")
    today_str = date.today().isoformat()

    cooldown_hours = float(cfg.get("notifications", {}).get("cooldown_hours", 12))
    notify_enabled = bool(cfg.get("notifications", {}).get("enabled", True)) and notify
    triggered_alerts: List[Dict[str, Any]] = []

    explore_items: List[Dict[str, Any]] = (
        prev_latest.get("explore", {}).get("items", []) if prev_same_origins else []
    )
    explore_updated_at: str = (
        prev_latest.get("explore", {}).get("updated_at", "") if prev_same_origins else ""
    )

    fixed_items: List[Dict[str, Any]] = (
        prev_latest.get("fixed", {}).get("items", []) if prev_same_origins else []
    )
    fixed_updated_at: str = (
        prev_latest.get("fixed", {}).get("updated_at", "") if prev_same_origins else ""
    )

    bargains_snapshot: Dict[str, Any] = (
        prev_latest.get("bargains", {}) if (prev_same_origins and isinstance(prev_latest.get("bargains"), dict)) else {}
    )

    # ---- MODE 1: EXPLORE (next N days lowest, multi-origin, round-trip default) ----
    if run_explore:
        window_days = max(3, min(90, int(exp_cfg.get("window_days", 30))))
        exp_trip_type = str(exp_cfg.get("trip_type") or "roundtrip")
        if exp_trip_type not in ("roundtrip", "oneway"):
            exp_trip_type = "roundtrip"
        stay_min = max(2, min(30, int(exp_cfg.get("stay_min_days", 3))))
        stay_max = max(stay_min, min(30, int(exp_cfg.get("stay_max_days", 7))))
        trip_suffix = f"rt{stay_min}_{stay_max}" if exp_trip_type == "roundtrip" else "ow"

        start_d = (date.today() + timedelta(days=1)).isoformat()
        end_d = (date.today() + timedelta(days=window_days)).isoformat()
        raw_dests = exp_cfg.get("destinations") or []

        dest_entries = []
        seen_dests = set()
        for d in raw_dests:
            d_code, d_name, d_dom = normalize_city(d.get("code") or d.get("name") or "")
            if d_code in seen_dests:
                continue
            seen_dests.add(d_code)
            dest_entries.append(
                {
                    "code": d_code,
                    "name": d_name,
                    "domestic": d_dom,
                    "threshold": d.get("threshold"),
                }
            )

        # Fetch per active origin (Ctrip fuzzy batch + overseas Google Flights cross-check/fallback + CSAir/FlyAI fallback)
        explore_max_dur = int(fix_cfg.get("max_duration_min", 0))
        fetched_by_origin: Dict[str, Dict[str, Dict[str, Any]]] = {}
        fetched_all_by_origin: Dict[str, Dict[str, List[Dict[str, Any]]]] = {}
        total_hits = 0
        for o in origins:
            o_code = o["code"]
            o_name = o["name"]
            o_dom = bool(o["domestic"])
            queryable = [d for d in dest_entries if d["code"] != o_code]
            o_map = fetch_ctrip_fuzzy_batch(
                o_code,
                o_name,
                queryable,
                start_d,
                end_d,
                trip_type=exp_trip_type,
                stay_min=stay_min,
                stay_max=stay_max,
            )
            per_dest_hits: Dict[str, List[Dict[str, Any]]] = {
                k: [v] for k, v in o_map.items() if v and v.get("price")
            }

            # Fallback 1: CSAir (domestic one-way only)
            if exp_trip_type == "oneway" and o_dom:
                missing_dom = [d["code"] for d in queryable if d["code"] not in o_map and d["domestic"]]
                if missing_dom:
                    cs_map = fetch_csair_minprice(o_code, missing_dom, start_d, end_d)
                    for k, v in cs_map.items():
                        o_map[k] = v
                        per_dest_hits.setdefault(k, []).append(v)

            # Overseas enrichment: cross-check pure-overseas hits & probe missing international routes via Google Flights
            gf_tasks: List[Tuple[Dict[str, Any], str, str]] = []
            for d in queryable:
                d_code = d["code"]
                is_overseas = _is_overseas_route(o_code, d_code)
                existing_hit = o_map.get(d_code)
                if is_overseas and existing_hit and existing_hit.get("depart_date"):
                    gf_tasks.append((d, str(existing_hit.get("depart_date") or ""), str(existing_hit.get("return_date") or "")))
                elif (not existing_hit) and (not _is_domestic_cn_route(o_code, d_code)):
                    gf_tasks.append((d, "", ""))

            if gf_tasks:
                def _probe_gf_explore(item: Tuple[Dict[str, Any], str, str]) -> Tuple[str, Optional[Dict[str, Any]]]:
                    d_item, hint_dep, hint_ret = item
                    res = fetch_google_flights_explore(
                        origin_code=o_code,
                        dest_code=d_item["code"],
                        start_date=start_d,
                        end_date=end_d,
                        trip_type=exp_trip_type,
                        stay_min=stay_min,
                        stay_max=stay_max,
                        hint_depart_date=hint_dep,
                        hint_return_date=hint_ret,
                        max_duration_min=explore_max_dur,
                    )
                    return d_item["code"], res

                with ThreadPoolExecutor(max_workers=min(2, len(gf_tasks))) as pool:
                    futs = [pool.submit(_probe_gf_explore, t) for t in gf_tasks]
                    for fut in as_completed(futs):
                        try:
                            d_code, g_hit = fut.result()
                        except Exception:
                            continue
                        if g_hit and g_hit.get("price"):
                            per_dest_hits.setdefault(d_code, []).append(g_hit)
                            cur_best = o_map.get(d_code)
                            if cur_best is None or float(g_hit["price"]) < float(cur_best["price"]):
                                o_map[d_code] = g_hit

            # Fallback 2: FlyAI range for any still-missing Greater China / domestic destination
            for d in queryable:
                if d["code"] not in o_map and not _is_overseas_route(o_code, d["code"]):
                    fb = fetch_flyai_range(
                        o_name,
                        d["name"],
                        start_d,
                        end_d,
                        trip_type=exp_trip_type,
                        stay_min=stay_min,
                        stay_max=stay_max,
                        origin_code=o_code,
                        dest_code=d["code"],
                    )
                    if fb:
                        o_map[d["code"]] = fb
                        per_dest_hits.setdefault(d["code"], []).append(fb)
                    time.sleep(random.uniform(0.45, 0.85))

            # Fallback 3: Ctrip one-way stitched pair for cold round-trip routes still missing
            if exp_trip_type == "roundtrip":
                for d in queryable:
                    if d["code"] not in o_map:
                        ow_pair = fetch_ctrip_fuzzy_ow_pair(
                            origin_code=o_code,
                            origin_name=o_name,
                            dest_code=d["code"],
                            dest_name=d["name"],
                            start_date=start_d,
                            end_date=end_d,
                            stay_min=stay_min,
                            stay_max=stay_max,
                        )
                        if ow_pair and ow_pair.get("price"):
                            o_map[d["code"]] = ow_pair
                            per_dest_hits.setdefault(d["code"], []).append(ow_pair)

            fetched_by_origin[o_code] = o_map
            fetched_all_by_origin[o_code] = per_dest_hits
            total_hits += len(o_map)

        explore_baselines = ensure_cycle_baselines(
            conn,
            origins=origins,
            dest_entries=dest_entries,
            trip_type=exp_trip_type,
            stay_min=stay_min,
            stay_max=stay_max,
            prefetched_first_window=fetched_by_origin if window_days == 30 else None,
        )

        cur = conn.execute(
            "INSERT INTO snapshots (fetched_at, origin, mode, status, route_count) VALUES (?, ?, ?, ?, ?)",
            (now_iso, ",".join(active_codes), "explore", "ok" if total_hits else "partial", total_hits),
        )
        snap_id = cur.lastrowid

        explore_items = []
        for d in dest_entries:
            d_code = d["code"]
            d_name = d["name"]
            threshold = float(d["threshold"]) if d.get("threshold") not in (None, "") else None
            ui_route_key = f"explore:{d_code}-{window_days}d-{trip_suffix}"

            valid_origins_for_dest = [o for o in origins if o["code"] != d_code]
            if not valid_origins_for_dest:
                explore_items.append(
                    {
                        "route_key": ui_route_key,
                        "to": d_code,
                        "to_name": d_name,
                        "trip_type": exp_trip_type,
                        "best_origin": origin_code,
                        "best_origin_name": origin_name,
                        "origin_offers": [],
                        "status": "same_city",
                        "price": None,
                        "depart_date": "",
                        "return_date": "",
                        "threshold": threshold,
                        "is_stale": False,
                        "below_threshold": False,
                        "is_30d_low": False,
                        "is_good_price": False,
                        "sparkline": [],
                        "jump_url": "",
                    }
                )
                continue

            evaluated_offers: List[Dict[str, Any]] = []
            for o in valid_origins_for_dest:
                o_code = o["code"]
                o_name = o["name"]
                db_rkey = f"explore:{o_code}-{d_code}-{window_days}d-{trip_suffix}"
                all_hits = (fetched_all_by_origin.get(o_code) or {}).get(d_code) or []
                hit = (fetched_by_origin.get(o_code) or {}).get(d_code)
                cb = explore_baselines.get(f"{o_code}-{d_code}-{exp_trip_type}")

                if hit and hit.get("price"):
                    if not all_hits:
                        all_hits = [hit]
                    gf_range: Optional[Tuple[float, float]] = None
                    for h in all_hits:
                        if not h.get("price"):
                            continue
                        if h.get("gf_typical_range") and gf_range is None:
                            gf_range = h["gf_typical_range"]
                        h_dep = str(h.get("depart_date") or "")
                        h_ret = str(h.get("return_date") or "") if exp_trip_type == "roundtrip" else ""
                        h_jump = h.get("jump_url") or ctrip_web_url(o_code, d_code, h_dep, h_ret)
                        conn.execute(
                            """
                            INSERT INTO fare_history (
                                snapshot_id, fetched_at, mode, route_key, origin, destination,
                                depart_date, return_date, price, currency, source, jump_url
                            ) VALUES (?, ?, 'explore', ?, ?, ?, ?, ?, ?, 'CNY', ?, ?)
                            """,
                            (
                                snap_id,
                                now_iso,
                                db_rkey,
                                o_code,
                                d_code,
                                h_dep,
                                h_ret,
                                float(h["price"]),
                                h.get("source", ""),
                                h_jump,
                            ),
                        )
                    conn.commit()

                    price = float(hit["price"])
                    dep_date = str(hit.get("depart_date") or "")
                    ret_date = str(hit.get("return_date") or "") if exp_trip_type == "roundtrip" else ""
                    jump_url = hit.get("jump_url") or ctrip_web_url(o_code, d_code, dep_date, ret_date)
                    provider_quotes = _build_provider_quotes(all_hits)
                    of_below_now = bool(threshold is not None and price <= threshold)
                    stats = compute_route_stats(
                        conn,
                        db_rkey,
                        price,
                        current_fetched_at=now_iso,
                        cycle_baseline=cb,
                        below_threshold=of_below_now,
                        current_source=str(hit.get("source") or ""),
                        fallback_price_range=gf_range,
                    )
                    evaluated_offers.append(
                        {
                            "origin": o_code,
                            "origin_name": o_name,
                            "db_rkey": db_rkey,
                            "price": price,
                            "depart_date": dep_date,
                            "return_date": ret_date,
                            "alt_dates": hit.get("alt_dates", []),
                            "source": hit.get("source", ""),
                            "provider_quotes": provider_quotes,
                            "jump_url": jump_url,
                            "is_stale": False,
                            "last_valid_at": now_iso,
                            "stats": stats,
                        }
                    )
                else:
                    last = last_valid_record(conn, db_rkey)
                    stale_price = float(last["price"]) if last and last.get("price") is not None else None
                    stats = compute_route_stats(
                        conn,
                        db_rkey,
                        stale_price,
                        cycle_baseline=cb,
                        below_threshold=False,
                        current_source=str(last["source"]) if last and last.get("source") else "",
                    )
                    default_ret_d = ""
                    if exp_trip_type == "roundtrip":
                        try:
                            stay_days = max(1, (stay_min + stay_max) // 2 - 1)
                            default_ret_d = (date.fromisoformat(start_d) + timedelta(days=stay_days)).isoformat()
                        except ValueError:
                            default_ret_d = ""
                    evaluated_offers.append(
                        {
                            "origin": o_code,
                            "origin_name": o_name,
                            "db_rkey": db_rkey,
                            "price": stale_price,
                            "depart_date": last["depart_date"] if last else "",
                            "return_date": last["return_date"] if last else "",
                            "alt_dates": [],
                            "source": last["source"] if last else "",
                            "provider_quotes": [],
                            "jump_url": (
                                last["jump_url"]
                                if last
                                else ctrip_web_url(o_code, d_code, start_d, default_ret_d)
                            ),
                            "is_stale": True,
                            "last_valid_at": last["fetched_at"] if last else "",
                            "stats": stats,
                        }
                    )

            # Pick cheapest non-stale offer; else cheapest stale offer
            evaluated_offers.sort(
                key=lambda x: (
                    1 if x["is_stale"] else 0,
                    x["price"] if x["price"] is not None else 1e12,
                )
            )
            winner = evaluated_offers[0]
            w_price = winner["price"]
            w_stats = winner["stats"]
            w_stale = bool(winner["is_stale"])
            below = bool(not w_stale and w_price is not None and threshold is not None and w_price <= threshold)

            if (
                not w_stale
                and w_price is not None
                and notify_enabled
                and (below or w_stats.get("broke_30d_low"))
                and should_alert(conn, winner["db_rkey"], cooldown_hours)
            ):
                reason = "below_threshold" if below else "new_30d_low"
                record_alert(conn, winner["db_rkey"], w_price, threshold, reason)
                badge = f"跌破 ¥{int(threshold)}" if below else "30天新低"
                trip_label = "往返" if exp_trip_type == "roundtrip" else "单程"
                date_label = (
                    f"{winner['depart_date']}~{winner['return_date']}"
                    if winner["return_date"]
                    else winner["depart_date"]
                )
                send_macos_notification(
                    f"✈️ {winner['origin_name']} → {d_name} {trip_label} ¥{int(w_price)}",
                    f"未来{window_days}天低价 · {badge}",
                    f"最低日期 {date_label}，点击桌面卡片查看详情",
                )
                triggered_alerts.append(
                    {"route_key": winner["db_rkey"], "reason": reason, "price": w_price}
                )

            compact_offers = []
            for of in evaluated_offers:
                of_p = of["price"]
                of_stale = bool(of["is_stale"])
                of_stats = of["stats"]
                of_below = bool(
                    not of_stale and of_p is not None and threshold is not None and of_p <= threshold
                )
                compact_offers.append(
                    {
                        "origin": of["origin"],
                        "origin_name": of["origin_name"],
                        "status": "ok" if not of_stale else ("stale" if of_p is not None else "unavailable"),
                        "price": of_p,
                        "depart_date": of["depart_date"],
                        "return_date": of["return_date"],
                        "alt_dates": of["alt_dates"],
                        "source": of["source"],
                        "provider_quotes": of.get("provider_quotes") or [],
                        "jump_url": of["jump_url"],
                        "is_stale": of_stale,
                        "last_valid_at": of["last_valid_at"],
                        "below_threshold": of_below,
                        "delta": of_stats.get("delta"),
                        "avg_7d": of_stats.get("avg_7d"),
                        "avg_30d": of_stats.get("avg_30d"),
                        "min_30d": of_stats.get("min_30d"),
                        "is_30d_low": bool(of_stats.get("is_30d_low")),
                        "is_good_price": bool(of_stats.get("is_good_price")),
                        "cycle_avg": of_stats.get("cycle_avg"),
                        "cycle_min": of_stats.get("cycle_min"),
                        "cycle_max": of_stats.get("cycle_max"),
                        "cycle_diff_pct": of_stats.get("cycle_diff_pct"),
                        "cycle_source": of_stats.get("cycle_source"),
                        "sparkline": of_stats.get("sparkline") or [],
                    }
                )

            explore_items.append(
                {
                    "route_key": ui_route_key,
                    "to": d_code,
                    "to_name": d_name,
                    "trip_type": exp_trip_type,
                    "best_origin": winner["origin"],
                    "best_origin_name": winner["origin_name"],
                    "origin_offers": compact_offers,
                    "status": "ok" if not w_stale else ("stale" if w_price is not None else "unavailable"),
                    "price": w_price,
                    "depart_date": winner["depart_date"],
                    "return_date": winner["return_date"],
                    "alt_dates": winner["alt_dates"],
                    "threshold": threshold,
                    "source": winner["source"],
                    "provider_quotes": winner.get("provider_quotes") or [],
                    "jump_url": winner["jump_url"],
                    "is_stale": w_stale,
                    "last_valid_at": winner["last_valid_at"],
                    "below_threshold": below,
                    **{k: v for k, v in w_stats.items() if k != "broke_30d_low"},
                }
            )

        explore_updated_at = now_iso

    # ---- MODE 2: FIXED DATE TRACKING (multi-origin, multi-source anti-jitter ledger) ----
    if run_fixed:
        raw_routes = fix_cfg.get("routes") or []
        default_fix_trip = str(fix_cfg.get("default_trip_type") or "roundtrip")
        default_stay_days = max(1, min(30, int(fix_cfg.get("default_stay_days", 4))))
        global_max_dur = int(fix_cfg.get("max_duration_min", 0))
        base_stay_min = max(2, min(30, int(exp_cfg.get("stay_min_days", 3))))
        base_stay_max = max(base_stay_min, min(30, int(exp_cfg.get("stay_max_days", 7))))

        # Ensure 180-day route baselines exist for all fixed destinations (hits 24h SQLite cache if already fetched)
        fixed_dests_by_trip: Dict[str, Dict[str, Dict[str, Any]]] = {}
        for rt in raw_routes:
            dc, dn, dd = normalize_city(rt.get("to") or rt.get("to_name") or "")
            rr = str(rt.get("return_date") or "")
            tt = str(rt.get("trip_type") or ("roundtrip" if rr else default_fix_trip))
            if tt not in ("roundtrip", "oneway"):
                tt = "roundtrip"
            fixed_dests_by_trip.setdefault(tt, {})[dc] = {"code": dc, "name": dn, "domestic": dd}

        fixed_baselines: Dict[str, Dict[str, Any]] = {}
        for tt, dest_map in fixed_dests_by_trip.items():
            fixed_baselines.update(
                ensure_cycle_baselines(
                    conn,
                    origins=origins,
                    dest_entries=list(dest_map.values()),
                    trip_type=tt,
                    stay_min=base_stay_min,
                    stay_max=base_stay_max,
                )
            )

        cur = conn.execute(
            "INSERT INTO snapshots (fetched_at, origin, mode, status, route_count) VALUES (?, ?, ?, ?, ?)",
            (now_iso, ",".join(active_codes), "fixed", "running", len(raw_routes)),
        )
        snap_id = cur.lastrowid

        fixed_items = []
        ok_count = 0
        route_calls = 0

        for rt in raw_routes:
            d_code, d_name, _ = normalize_city(rt.get("to") or rt.get("to_name") or "")
            to_name = d_name
            dep_date = str(rt.get("date") or "")
            raw_ret = str(rt.get("return_date") or "")
            rt_trip_type = str(rt.get("trip_type") or ("roundtrip" if raw_ret else default_fix_trip))
            if rt_trip_type not in ("roundtrip", "oneway"):
                rt_trip_type = "roundtrip"

            ret_date = raw_ret
            if rt_trip_type == "roundtrip" and not ret_date and dep_date:
                try:
                    ret_date = (date.fromisoformat(dep_date) + timedelta(days=default_stay_days)).isoformat()
                except ValueError:
                    ret_date = ""
            elif rt_trip_type == "oneway":
                ret_date = ""

            cabin = str(rt.get("cabin") or "economy")
            direct_only = bool(rt.get("direct_only", False))
            focus_flight = str(rt.get("focus_flight") or "").strip().upper()
            threshold = float(rt["threshold"]) if rt.get("threshold") not in (None, "") else None
            raw_rt_dur = rt.get("max_duration_min")
            route_max_dur = int(raw_rt_dur) if raw_rt_dur not in (None, "") else global_max_dur
            dir_tag = "dir" if direct_only else "any"
            fl_tag = focus_flight or "all"
            ui_route_key = f"fixed:{d_code}-{dep_date}-{ret_date or 'ow'}-{cabin}-{dir_tag}-{fl_tag}"

            if dep_date and dep_date < today_str:
                fixed_items.append(
                    {
                        "route_key": ui_route_key,
                        "to": d_code,
                        "to_name": to_name,
                        "date": dep_date,
                        "return_date": ret_date,
                        "trip_type": rt_trip_type,
                        "best_origin": origin_code,
                        "best_origin_name": origin_name,
                        "origin_offers": [],
                        "cabin": cabin,
                        "direct_only": direct_only,
                        "focus_flight": focus_flight,
                        "max_duration_min": route_max_dur,
                        "threshold": threshold,
                        "status": "expired",
                        "price": None,
                        "is_stale": False,
                        "below_threshold": False,
                        "is_30d_low": False,
                        "is_good_price": False,
                        "sparkline": [],
                        "jump_url": "",
                    }
                )
                continue

            valid_origins_for_route = [o for o in origins if o["code"] != d_code]
            if not valid_origins_for_route:
                fixed_items.append(
                    {
                        "route_key": ui_route_key,
                        "to": d_code,
                        "to_name": to_name,
                        "date": dep_date,
                        "return_date": ret_date,
                        "trip_type": rt_trip_type,
                        "best_origin": origin_code,
                        "best_origin_name": origin_name,
                        "origin_offers": [],
                        "cabin": cabin,
                        "direct_only": direct_only,
                        "focus_flight": focus_flight,
                        "max_duration_min": route_max_dur,
                        "threshold": threshold,
                        "status": "same_city",
                        "price": None,
                        "is_stale": False,
                        "below_threshold": False,
                        "is_30d_low": False,
                        "is_good_price": False,
                        "sparkline": [],
                        "jump_url": "",
                    }
                )
                continue

            evaluated_offers = []
            for o in valid_origins_for_route:
                o_code = o["code"]
                o_name = o["name"]
                db_rkey = f"fixed:{o_code}-{d_code}-{dep_date}-{ret_date or 'ow'}-{cabin}-{dir_tag}-{fl_tag}"
                cb = fixed_baselines.get(f"{o_code}-{d_code}-{rt_trip_type}")

                if route_calls > 0:
                    time.sleep(random.uniform(0.5, 1.1))
                route_calls += 1

                hits = _fetch_fixed_multisource(
                    origin_code=o_code,
                    origin_name=o_name,
                    dest_code=d_code,
                    dest_name=to_name,
                    depart_date=dep_date,
                    return_date=ret_date,
                    trip_type=rt_trip_type,
                    cabin=cabin,
                    direct_only=direct_only,
                    focus_flight=focus_flight,
                    max_duration_min=route_max_dur,
                )

                if hits:
                    gf_range: Optional[Tuple[float, float]] = None
                    for h in hits:
                        if h.get("gf_typical_range") and gf_range is None:
                            gf_range = h["gf_typical_range"]
                        h_price = float(h["price"])
                        h_focus = float(h["focus_price"]) if h.get("focus_price") else None
                        conn.execute(
                            """
                            INSERT INTO fare_history (
                                snapshot_id, fetched_at, mode, route_key, origin, destination,
                                depart_date, return_date, price, direct_min, currency, is_direct,
                                airline, flight_no, depart_time, arrive_time, duration_min,
                                focus_flight, focus_price, source, jump_url
                            ) VALUES (?, ?, 'fixed', ?, ?, ?, ?, ?, ?, ?, 'CNY', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                            """,
                            (
                                snap_id,
                                now_iso,
                                db_rkey,
                                o_code,
                                d_code,
                                dep_date,
                                ret_date,
                                h_price,
                                h.get("direct_min"),
                                1 if h.get("is_direct") else 0,
                                h.get("airline", ""),
                                h.get("flight_no", ""),
                                h.get("depart_time", ""),
                                h.get("arrive_time", ""),
                                int(h.get("duration_min") or 0),
                                focus_flight,
                                h_focus,
                                h.get("source", ""),
                                h.get("jump_url", ""),
                            ),
                        )
                    conn.commit()

                    hit = hits[0]
                    price = float(hit["price"])
                    focus_p = float(hit["focus_price"]) if hit.get("focus_price") else None
                    eff_price = focus_p if (focus_flight and focus_p is not None) else price
                    provider_quotes = _build_provider_quotes(hits, use_focus=bool(focus_flight))
                    of_below_now = bool(threshold is not None and eff_price <= threshold)
                    stats = compute_route_stats(
                        conn,
                        db_rkey,
                        eff_price,
                        current_fetched_at=now_iso,
                        use_focus=bool(focus_flight),
                        cycle_baseline=cb,
                        below_threshold=of_below_now,
                        current_source=str(hit.get("source") or ""),
                        fallback_price_range=gf_range,
                    )
                    evaluated_offers.append(
                        {
                            "origin": o_code,
                            "origin_name": o_name,
                            "db_rkey": db_rkey,
                            "price": price,
                            "eff_price": eff_price,
                            "focus_price": focus_p,
                            "direct_min": hit.get("direct_min"),
                            "is_direct": hit.get("is_direct"),
                            "airline": hit.get("airline", ""),
                            "flight_no": hit.get("flight_no", ""),
                            "depart_time": hit.get("depart_time", ""),
                            "arrive_time": hit.get("arrive_time", ""),
                            "duration_min": int(hit.get("duration_min") or 0),
                            "source": hit.get("source", ""),
                            "provider_quotes": provider_quotes,
                            "jump_url": hit.get("jump_url", ""),
                            "is_stale": False,
                            "last_valid_at": now_iso,
                            "stats": stats,
                        }
                    )
                else:
                    last = last_valid_record(conn, db_rkey)
                    stale_price = float(last["price"]) if last and last.get("price") is not None else None
                    stale_focus = float(last["focus_price"]) if last and last.get("focus_price") is not None else None
                    eff_stale = stale_focus if (focus_flight and stale_focus is not None) else stale_price
                    last_src = str(last.get("source") or "") if last else ""
                    stats = compute_route_stats(
                        conn,
                        db_rkey,
                        eff_stale,
                        use_focus=bool(focus_flight),
                        cycle_baseline=cb,
                        below_threshold=False,
                        current_source=last_src,
                    )
                    evaluated_offers.append(
                        {
                            "origin": o_code,
                            "origin_name": o_name,
                            "db_rkey": db_rkey,
                            "price": stale_price,
                            "eff_price": eff_stale,
                            "focus_price": stale_focus,
                            "direct_min": last["direct_min"] if last else None,
                            "is_direct": (
                                bool(last["is_direct"])
                                if last and _source_provider(last_src) in ("flyai", "google")
                                else None
                            ),
                            "airline": last["airline"] if last else "",
                            "flight_no": last["flight_no"] if last else "",
                            "depart_time": last["depart_time"] if last else "",
                            "arrive_time": last["arrive_time"] if last else "",
                            "duration_min": int(last["duration_min"] or 0) if last else 0,
                            "source": last_src,
                            "provider_quotes": [],
                            "jump_url": (
                                last["jump_url"]
                                if last
                                else (
                                    google_flights_web_url(o_code, d_code, dep_date, ret_date, cabin=cabin, direct_only=direct_only)
                                    if _is_overseas_route(o_code, d_code)
                                    else ctrip_web_url(o_code, d_code, dep_date, ret_date)
                                )
                            ),
                            "is_stale": True,
                            "last_valid_at": last["fetched_at"] if last else "",
                            "stats": stats,
                        }
                    )

            evaluated_offers.sort(
                key=lambda x: (
                    1 if x["is_stale"] else 0,
                    x["eff_price"] if x["eff_price"] is not None else 1e12,
                )
            )
            winner = evaluated_offers[0]
            w_stale = bool(winner["is_stale"])
            w_eff = winner["eff_price"]
            w_stats = winner["stats"]
            if not w_stale and w_eff is not None:
                ok_count += 1

            below = bool(not w_stale and w_eff is not None and threshold is not None and w_eff <= threshold)
            if (
                not w_stale
                and w_eff is not None
                and notify_enabled
                and (below or w_stats.get("broke_30d_low"))
                and should_alert(conn, winner["db_rkey"], cooldown_hours)
            ):
                reason = "below_threshold" if below else "new_30d_low"
                record_alert(conn, winner["db_rkey"], w_eff, threshold, reason)
                badge = f"跌破 ¥{int(threshold)}" if below else "30天新低"
                trip_label = "往返" if ret_date else "单程"
                date_label = f"{dep_date}~{ret_date}" if ret_date else dep_date
                fl_label = f"{winner.get('airline', '')} {winner.get('flight_no', '')}".strip()
                dir_txt = ""
                if winner.get("is_direct") is True:
                    dir_txt = "直飞"
                elif winner.get("is_direct") is False:
                    dir_txt = "中转"
                detail = " ".join(x for x in [fl_label, dir_txt] if x) or f"{trip_label}低价"
                send_macos_notification(
                    f"✈️ {winner['origin_name']} → {to_name} {trip_label} ¥{int(w_eff)}",
                    f"{date_label} · {badge}",
                    f"{detail}，点击桌面卡片订票",
                )
                triggered_alerts.append(
                    {"route_key": winner["db_rkey"], "reason": reason, "price": w_eff}
                )

            compact_offers = []
            for of in evaluated_offers:
                of_eff = of["eff_price"]
                of_stale = bool(of["is_stale"])
                of_stats = of["stats"]
                of_below = bool(
                    not of_stale and of_eff is not None and threshold is not None and of_eff <= threshold
                )
                compact_offers.append(
                    {
                        "origin": of["origin"],
                        "origin_name": of["origin_name"],
                        "status": "ok" if not of_stale else ("stale" if of_eff is not None else "unavailable"),
                        "price": of_eff,
                        "raw_price": of["price"],
                        "focus_price": of["focus_price"],
                        "direct_min": of["direct_min"],
                        "is_direct": of["is_direct"],
                        "airline": of["airline"],
                        "flight_no": of["flight_no"],
                        "depart_time": of["depart_time"],
                        "arrive_time": of["arrive_time"],
                        "duration_min": of["duration_min"],
                        "depart_date": dep_date,
                        "return_date": ret_date,
                        "source": of["source"],
                        "provider_quotes": of.get("provider_quotes") or [],
                        "jump_url": of["jump_url"],
                        "is_stale": of_stale,
                        "last_valid_at": of["last_valid_at"],
                        "below_threshold": of_below,
                        "delta": of_stats.get("delta"),
                        "avg_7d": of_stats.get("avg_7d"),
                        "avg_30d": of_stats.get("avg_30d"),
                        "min_30d": of_stats.get("min_30d"),
                        "is_30d_low": bool(of_stats.get("is_30d_low")),
                        "is_good_price": bool(of_stats.get("is_good_price")),
                        "cycle_avg": of_stats.get("cycle_avg"),
                        "cycle_min": of_stats.get("cycle_min"),
                        "cycle_max": of_stats.get("cycle_max"),
                        "cycle_diff_pct": of_stats.get("cycle_diff_pct"),
                        "cycle_source": of_stats.get("cycle_source"),
                        "sparkline": of_stats.get("sparkline") or [],
                    }
                )

            fixed_items.append(
                {
                    "route_key": ui_route_key,
                    "to": d_code,
                    "to_name": to_name,
                    "date": dep_date,
                    "return_date": ret_date,
                    "trip_type": rt_trip_type,
                    "best_origin": winner["origin"],
                    "best_origin_name": winner["origin_name"],
                    "origin_offers": compact_offers,
                    "cabin": cabin,
                    "direct_only": direct_only,
                    "focus_flight": focus_flight,
                    "focus_price": winner["focus_price"],
                    "max_duration_min": route_max_dur,
                    "threshold": threshold,
                    "status": "ok" if not w_stale else ("stale" if w_eff is not None else "unavailable"),
                    "price": winner["price"],
                    "direct_min": winner["direct_min"],
                    "is_direct": winner["is_direct"],
                    "airline": winner["airline"],
                    "flight_no": winner["flight_no"],
                    "depart_time": winner["depart_time"],
                    "arrive_time": winner["arrive_time"],
                    "duration_min": winner["duration_min"],
                    "source": winner["source"],
                    "provider_quotes": winner.get("provider_quotes") or [],
                    "jump_url": winner["jump_url"],
                    "is_stale": w_stale,
                    "last_valid_at": winner["last_valid_at"],
                    "below_threshold": below,
                    **{k: v for k, v in w_stats.items() if k != "broke_30d_low"},
                }
            )

        conn.execute(
            "UPDATE snapshots SET status = ?, route_count = ? WHERE id = ?",
            ("ok" if ok_count == len(raw_routes) else "partial", ok_count, snap_id),
        )
        conn.commit()
        fixed_updated_at = now_iso

    # ---- MODE 3: SAME-DATE BARGAIN DISCOVERY (aligned with fixed dates) ----
    if run_bargains:
        bargains_snapshot = discover_fixed_date_bargains(
            conn=conn,
            cfg=cfg,
            origins=origins,
            today_str=today_str,
            now_iso=now_iso,
        )
    elif not bargains_snapshot:
        barg_cfg = cfg.get("bargains") or {}
        bargains_snapshot = {
            "enabled": bool(barg_cfg.get("enabled", True)),
            "scope": str(barg_cfg.get("scope") or "intl"),
            "max_items": int(barg_cfg.get("max_items", 3)),
            "max_price_intl": float(barg_cfg.get("max_price_intl", 1600)),
            "max_price_domestic": float(barg_cfg.get("max_price_domestic", 650)),
            "min_discount_pct": float(barg_cfg.get("min_discount_pct", 20.0)),
            "verify_flyai": bool(barg_cfg.get("verify_flyai", False)),
            "date_windows": [],
            "updated_at": "",
            "by_origin": {o["code"]: [] for o in origins},
        }

    prune_old_history(conn, keep_days=90)
    conn.close()

    latest = {
        "schema_version": 2,
        "updated_at": now_iso,
        "origin": {
            "code": origin_code,
            "name": origin_name,
            "mode": cfg.get("origin_mode", "auto"),
            "source": origin_source,
            "domestic": origin_domestic,
        },
        "origins": origins,
        "explore": {
            "window_days": int(exp_cfg.get("window_days", 30)),
            "trip_type": str(exp_cfg.get("trip_type") or "roundtrip"),
            "stay_min_days": int(exp_cfg.get("stay_min_days", 3)),
            "stay_max_days": int(exp_cfg.get("stay_max_days", 7)),
            "interval_hours": exp_interval,
            "updated_at": explore_updated_at,
            "items": explore_items,
        },
        "fixed": {
            "interval_hours": fix_interval,
            "max_duration_min": int(fix_cfg.get("max_duration_min", 0)),
            "updated_at": fixed_updated_at,
            "items": fixed_items,
        },
        "bargains": bargains_snapshot,
        "triggered_alerts": triggered_alerts,
    }
    atomic_write_json(LATEST_PATH, latest)
    return latest


# ---------------------------------------------------------------------------
# CLI Interface
# ---------------------------------------------------------------------------
def print_status(latest: Dict[str, Any]) -> None:
    origins = latest.get("origins") or [latest.get("origin", {})]
    orig_str = " + ".join(
        f"{o.get('name')}({o.get('code')})" for o in origins if o.get("code")
    )
    o0 = latest.get("origin", {})
    print(f"📍 出发地: {orig_str}  [模式={o0.get('mode')}, 主来源={o0.get('source')}]")
    print(f"🕒 更新时间: {latest.get('updated_at')}")

    exp = latest.get("explore", {})
    exp_trip = "往返" if exp.get("trip_type", "roundtrip") == "roundtrip" else "单程"
    stay_info = (
        f" · 行程{exp.get('stay_min_days', 3)}-{exp.get('stay_max_days', 7)}天"
        if exp_trip == "往返"
        else ""
    )
    print(
        f"\n=== 随时出发（未来 {exp.get('window_days')} 天{exp_trip}{stay_info} · 更新于 {exp.get('updated_at') or '未抓取'}）==="
    )
    for it in exp.get("items", []):
        p = f"¥{int(it['price'])}" if it.get("price") is not None else "暂无"
        orig_badge = f"[{it.get('best_origin_name', '')}出发]" if it.get("best_origin_name") else ""
        dep = it.get("depart_date") or "-"
        ret = it.get("return_date") or ""
        dt_str = f"{dep}~{ret}" if ret else dep
        flags = []
        if it.get("is_stale"):
            flags.append("⚠️旧价" if it.get("price") is not None else "⚪暂无日历价")
        elif it.get("price") is not None:
            if it.get("source") == "ctrip_fuzzy_ow_pair":
                flags.append("🧩单程拼价")
            pct = it.get("cycle_diff_pct")
            pct_s = f"{pct:+.0f}%" if pct is not None else ""
            if it.get("is_good_price"):
                flags.append(f"🟢好价{pct_s}")
            elif it.get("source") != "ctrip_fuzzy_ow_pair" or it.get("cycle_source") != "insufficient":
                flags.append(f"🔴偏高{pct_s}" if (pct is not None and pct > 0) else f"🔴非好价{pct_s}")
        if it.get("below_threshold"):
            flags.append("💰破阈")
        if it.get("is_30d_low"):
            flags.append("🔥30天新低")
        th = f"阈值¥{int(it['threshold'])}" if it.get("threshold") else ""
        offers_str = ""
        offers = it.get("origin_offers") or []
        if len(offers) > 1:
            parts = []
            for of in offers:
                if of.get("price") is not None:
                    tag_ow = "(拼)" if of.get("source") == "ctrip_fuzzy_ow_pair" else ""
                    parts.append(f"{of['origin_name']}¥{int(of['price'])}{tag_ow}")
                else:
                    parts.append(f"{of['origin_name']}--")
            offers_str = " (" + " / ".join(parts) + ")"
        print(
            f"  {it['to_name']:4s} ({it['to']}) {orig_badge:8s} {p:>6s}  {dt_str:21s}  {th:9s} {' '.join(flags)}{offers_str}"
        )

    fix = latest.get("fixed", {})
    print(f"\n=== 固定日期（更新于 {fix.get('updated_at') or '未抓取'}）===")
    for it in fix.get("items", []):
        disp_p = it.get("focus_price") if it.get("focus_price") is not None else it.get("price")
        p = f"¥{int(disp_p)}" if disp_p is not None else "暂无"
        orig_badge = f"[{it.get('best_origin_name', '')}出发]" if it.get("best_origin_name") else ""
        dep = it.get("date") or "-"
        ret = it.get("return_date") or ""
        dt_str = f"{dep}~{ret}" if ret else f"{dep} (单程)"
        is_dir = it.get("is_direct")
        tag = "直飞" if is_dir is True else ("中转" if is_dir is False else "往返")
        fl = f"{it.get('airline', '')} {it.get('flight_no', '')}".strip()
        flags = []
        if it.get("is_stale"):
            flags.append("⚠️旧价" if disp_p is not None else "⚪暂无报价")
        elif disp_p is not None:
            if it.get("source") == "ctrip_fuzzy_ow_pair":
                flags.append("🧩单程拼价")
            pct = it.get("cycle_diff_pct")
            pct_s = f"{pct:+.0f}%" if pct is not None else ""
            if it.get("is_good_price"):
                flags.append(f"🟢好价{pct_s}")
            elif it.get("source") != "ctrip_fuzzy_ow_pair" or it.get("cycle_source") != "insufficient":
                flags.append(f"🔴偏高{pct_s}" if (pct is not None and pct > 0) else f"🔴非好价{pct_s}")
        if it.get("below_threshold"):
            flags.append("💰破阈")
        if it.get("is_30d_low"):
            flags.append("🔥30天新低")
        th = f"阈值¥{int(it['threshold'])}" if it.get("threshold") else ""
        src_lbl = _provider_label(str(it.get("source") or ""))
        src_tag = f"[{src_lbl}]" if src_lbl else ""
        pq_str = ""
        pqs = it.get("provider_quotes") or []
        if len(pqs) > 1:
            pq_str = " {" + " / ".join(f"{q['label']}¥{int(q['price'])}" for q in pqs) + "}"
        offers_str = ""
        offers = it.get("origin_offers") or []
        if len(offers) > 1:
            parts = [
                f"{of['origin_name']}¥{int(of['price'])}"
                if of.get("price") is not None
                else f"{of['origin_name']}--"
                for of in offers
            ]
            offers_str = " (" + " / ".join(parts) + ")"
        dur_min = int(it.get("duration_min") or 0)
        dur_s = f"{dur_min // 60}h{dur_min % 60:02d}m" if dur_min > 0 else ""
        print(
            f"  {it['to_name']:4s} ({it['to']}) {orig_badge:8s} {dt_str:21s}  {p:>6s} {src_tag:8s} {tag} {fl:16s} {dur_s:6s} {th:9s} {' '.join(flags)}{pq_str}{offers_str}"
        )

    barg = latest.get("bargains") or {}
    if barg.get("enabled", True):
        scope_map = {"intl": "境外/港澳台", "all": "国内+境外", "domestic": "仅国内"}
        sc_lbl = scope_map.get(str(barg.get("scope") or "intl"), "境外/港澳台")
        print(
            f"\n=== 🔥 同期羊毛（{sc_lbl} · 对齐固定日期 · 更新于 {barg.get('updated_at') or '未抓取'}）==="
        )
        by_origin = barg.get("by_origin") or {}
        any_deal = False
        for o in origins:
            oc = o.get("code")
            on = o.get("name") or oc
            deals = by_origin.get(oc) or []
            if not deals:
                continue
            any_deal = True
            print(f"  [{on}出发 {oc}]")
            for d in deals:
                p = f"¥{int(round(float(d['price'])))}"
                dep = d.get("depart_date") or "-"
                ret = d.get("return_date") or ""
                dt_str = f"{dep}~{ret}" if ret else f"{dep} (单程)"
                pct = d.get("cycle_diff_pct")
                pct_s = f"较均价{pct:+.0f}%" if pct is not None else ""
                avg_s = f"均¥{int(round(float(d['cycle_avg'])))}" if d.get("cycle_avg") else ""
                v_tag = ""
                if d.get("verified"):
                    v_prov = _provider_label(str(d.get("source") or ""))
                    v_tag = f" [{v_prov}核验]" if v_prov else " [已核验]"
                print(
                    f"    {d.get('to_name', ''):4s} ({d.get('to', '')}) {dt_str:21s}  {p:>6s}  [{d.get('bargain_tag', '')}] {pct_s} {avg_s} {d.get('country', '')}{v_tag}"
                )
        if not any_deal:
            print("  暂无匹配固定日期的羊毛推荐")


def _dedup_city_codes(items: List[str]) -> List[str]:
    out: List[str] = []
    seen = set()
    for raw in items:
        s = raw.strip()
        if not s:
            continue
        code, _, _ = normalize_city(s)
        if code not in seen:
            seen.add(code)
            out.append(code)
    return out


def main() -> int:
    parser = argparse.ArgumentParser(description="FlightRunner Price Engine")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_fetch = sub.add_parser("fetch", help="Fetch latest prices")
    p_fetch.add_argument("--mode", choices=["all", "explore", "fixed", "bargains"], default="all")
    p_fetch.add_argument("--notify", action="store_true", help="Send macOS alerts on threshold/30d low")
    p_fetch.add_argument("--if-due", action="store_true", help="Skip if interval_hours has not elapsed")
    p_fetch.add_argument("--json", action="store_true", help="Output raw JSON snapshot")

    sub.add_parser("status", help="Show latest cached snapshot")

    p_coords = sub.add_parser("resolve-coords", help="Resolve lat/lon to nearest airport/city")
    p_coords.add_argument("--lat", type=float, required=True)
    p_coords.add_argument("--lon", type=float, required=True)
    p_coords.add_argument("--country", default="", help="Optional ISO country code from CLGeocoder (e.g. CN)")
    p_coords.add_argument("--save", action="store_true", help="Save into config as CoreLocation origin")

    p_ip = sub.add_parser("resolve-ip", help="Fallback IP geolocation")
    p_ip.add_argument("--save", action="store_true", help="Save into config as IP origin")

    p_search = sub.add_parser("search-city", help="Search global cities/airports (local + online autocomplete)")
    p_search.add_argument("query", help="City name, country, pinyin, or IATA code")
    p_search.add_argument("--limit", type=int, default=8)

    p_cfg = sub.add_parser("config", help="Read or modify configuration")
    cfg_sub = p_cfg.add_subparsers(dest="cfg_cmd", required=True)
    cfg_sub.add_parser("show")

    p_set_orig = cfg_sub.add_parser("set-origin")
    p_set_orig.add_argument("--mode", choices=["auto", "manual"], required=True)
    p_set_orig.add_argument("--city", default="", help="Single city name or IATA when mode=manual")
    p_set_orig.add_argument("--cities", default="", help="Comma-separated cities for multi-origin manual mode")
    p_set_orig.add_argument("--extra", default=None, help="Comma-separated extra origins in auto mode")

    p_add_orig = cfg_sub.add_parser("add-origin")
    p_add_orig.add_argument("--city", required=True)

    p_rm_orig = cfg_sub.add_parser("remove-origin")
    p_rm_orig.add_argument("--city", required=True)

    p_win = cfg_sub.add_parser("set-window")
    p_win.add_argument("--days", type=int, required=True)

    p_trip = cfg_sub.add_parser("set-trip")
    p_trip.add_argument("--type", choices=["roundtrip", "oneway"], required=True)
    p_trip.add_argument("--stay-min", type=int, default=None)
    p_trip.add_argument("--stay-max", type=int, default=None)

    p_add_exp = cfg_sub.add_parser("add-explore")
    p_add_exp.add_argument("--to", required=True, help="City name or IATA")
    p_add_exp.add_argument("--threshold", type=float, default=None)

    p_rm_exp = cfg_sub.add_parser("remove-explore")
    p_rm_exp.add_argument("--to", required=True)

    p_add_fix = cfg_sub.add_parser("add-fixed")
    p_add_fix.add_argument("--to", required=True)
    p_add_fix.add_argument("--date", required=True)
    p_add_fix.add_argument("--return-date", default="")
    p_add_fix.add_argument("--oneway", action="store_true")
    p_add_fix.add_argument("--threshold", type=float, default=None)
    p_add_fix.add_argument("--focus-flight", default="")
    p_add_fix.add_argument("--direct-only", action="store_true")
    p_add_fix.add_argument("--max-hours", type=float, default=None, help="Per-route max duration in hours (0=auto, -1=unlimited)")

    p_fix_dur = cfg_sub.add_parser("set-fixed-duration")
    p_fix_dur.add_argument("--max-minutes", type=int, default=None, help="Global fixed max duration in minutes (0=smart auto, -1=unlimited)")
    p_fix_dur.add_argument("--max-hours", type=float, default=None, help="Global fixed max duration in hours (0=smart auto, -1=unlimited)")
    p_fix_dur.add_argument("--auto", action="store_true", help="Use smart adaptive anti-detour filter")
    p_fix_dur.add_argument("--unlimited", action="store_true", help="Disable duration limit")

    p_rm_fix = cfg_sub.add_parser("remove-fixed")
    p_rm_fix.add_argument("--to", required=True)
    p_rm_fix.add_argument("--date", default="")

    cfg_sub.add_parser("prune-expired")

    p_barg = cfg_sub.add_parser("set-bargains")
    p_barg.add_argument("--enable", dest="enabled", action="store_true", default=None)
    p_barg.add_argument("--disable", dest="enabled", action="store_false")
    p_barg.add_argument("--scope", choices=["intl", "all", "domestic"], default=None)
    p_barg.add_argument("--max-items", type=int, default=None)
    p_barg.add_argument("--max-price-intl", type=float, default=None)
    p_barg.add_argument("--max-price-domestic", type=float, default=None)
    p_barg.add_argument("--min-discount", type=float, default=None)
    p_barg.add_argument("--verify-flyai", dest="verify_flyai", action="store_true", default=None)
    p_barg.add_argument("--no-verify-flyai", dest="verify_flyai", action="store_false")

    args = parser.parse_args()

    if args.cmd == "fetch":
        latest = run_fetch(mode=args.mode, notify=args.notify, if_due=args.if_due)
        if args.json:
            print(json.dumps(latest, ensure_ascii=False, indent=2))
        else:
            print_status(latest)
        return 0

    if args.cmd == "status":
        latest = load_previous_latest()
        if not latest:
            print("尚无缓存数据，请先运行 fetch。")
            return 1
        print_status(latest)
        return 0

    if args.cmd == "resolve-coords":
        res = resolve_coords(args.lat, args.lon, country_code=args.country)
        res["source"] = "corelocation"
        if args.save:
            cfg = load_config()
            cfg["resolved_origin"] = res["city_code"]
            cfg["resolved_origin_name"] = res["name"]
            cfg["resolved_origin_source"] = "corelocation"
            cfg["resolved_at"] = datetime.now().isoformat(timespec="seconds")
            save_config(cfg)
        print(json.dumps(res, ensure_ascii=False))
        return 0

    if args.cmd == "resolve-ip":
        res = resolve_ip_origin()
        if not res:
            print(json.dumps({"error": "ip_lookup_failed"}))
            return 1
        if args.save:
            cfg = load_config()
            cfg["resolved_origin"] = res["city_code"]
            cfg["resolved_origin_name"] = res["name"]
            cfg["resolved_origin_source"] = "ip"
            cfg["resolved_at"] = datetime.now().isoformat(timespec="seconds")
            save_config(cfg)
        print(json.dumps(res, ensure_ascii=False))
        return 0

    if args.cmd == "search-city":
        q = args.query.strip()
        q_low = q.lower()
        q_up = q.upper()
        local_hits = []
        seen = set()
        for a in AIRPORTS:
            cc = str(a.get("city_code") or a.get("code") or "").upper()
            if cc in seen:
                continue
            if (
                cc == q_up
                or str(a.get("code") or "").upper() == q_up
                or q in str(a.get("name") or "")
                or q_low in str(a.get("en") or "").lower()
                or q_low in str(a.get("pinyin") or "").lower()
                or q_low == str(a.get("short_pinyin") or "").lower()
                or q in str(a.get("country") or "")
                or any(q_low in str(al).lower() for al in (a.get("aliases") or []))
            ):
                seen.add(cc)
                local_hits.append(
                    {
                        "code": cc,
                        "name": a.get("name"),
                        "en": a.get("en"),
                        "country": a.get("country", ""),
                        "source": "local",
                    }
                )
        online_hits = search_online_cities(q, limit=args.limit)
        for h in online_hits:
            if h["code"] not in seen:
                seen.add(h["code"])
                local_hits.append(
                    {
                        "code": h["code"],
                        "name": h["name"],
                        "en": h["en"],
                        "country": h["country"],
                        "source": "online",
                    }
                )
        print(json.dumps(local_hits[: args.limit], ensure_ascii=False, indent=2))
        return 0

    if args.cmd == "config":
        cfg = load_config()
        if args.cfg_cmd == "show":
            print(json.dumps(cfg, ensure_ascii=False, indent=2))
            return 0
        if args.cfg_cmd == "set-origin":
            cfg["origin_mode"] = args.mode
            if args.cities:
                codes = _dedup_city_codes(args.cities.split(","))
                if codes:
                    cfg["manual_origins"] = codes
                    cfg["manual_origin"] = codes[0]
                    if args.mode == "manual":
                        c_code, c_name, _ = normalize_city(codes[0])
                        cfg["resolved_origin"] = c_code
                        cfg["resolved_origin_name"] = c_name
                        cfg["resolved_origin_source"] = "manual"
            elif args.city:
                c_code, c_name, _ = resolve_city_with_online(args.city)
                cfg["manual_origin"] = c_code
                cfg["manual_origins"] = [c_code]
                if args.mode == "manual":
                    cfg["resolved_origin"] = c_code
                    cfg["resolved_origin_name"] = c_name
                    cfg["resolved_origin_source"] = "manual"
            if args.extra is not None:
                cfg["extra_origins"] = _dedup_city_codes(args.extra.split(","))
            save_config(cfg)
            print(json.dumps(cfg, ensure_ascii=False, indent=2))
            return 0
        if args.cfg_cmd == "add-origin":
            c_code, c_name, _ = resolve_city_with_online(args.city)
            if cfg.get("origin_mode") == "manual":
                cur_list = _dedup_city_codes(list(cfg.get("manual_origins") or [cfg.get("manual_origin") or "SZX"]))
                if c_code not in cur_list:
                    cur_list.append(c_code)
                cfg["manual_origins"] = cur_list
                cfg["manual_origin"] = cur_list[0]
            else:
                cur_list = _dedup_city_codes(list(cfg.get("extra_origins") or []))
                if c_code not in cur_list:
                    cur_list.append(c_code)
                cfg["extra_origins"] = cur_list
            save_config(cfg)
            print(f"已添加出发地: {c_name} ({c_code})")
            return 0
        if args.cfg_cmd == "remove-origin":
            c_code, _, _ = normalize_city(args.city)
            if cfg.get("origin_mode") == "manual":
                cur_list = [x for x in _dedup_city_codes(list(cfg.get("manual_origins") or [])) if x != c_code]
                if cur_list:
                    cfg["manual_origins"] = cur_list
                    cfg["manual_origin"] = cur_list[0]
            else:
                cfg["extra_origins"] = [
                    x for x in _dedup_city_codes(list(cfg.get("extra_origins") or [])) if x != c_code
                ]
            save_config(cfg)
            print(f"已移除出发地: {c_code}")
            return 0
        if args.cfg_cmd == "set-window":
            cfg.setdefault("explore", {})["window_days"] = max(3, min(90, args.days))
            save_config(cfg)
            print(f"探索窗口已更新为未来 {cfg['explore']['window_days']} 天")
            return 0
        if args.cfg_cmd == "set-trip":
            exp = cfg.setdefault("explore", {})
            exp["trip_type"] = args.type
            if args.stay_min is not None:
                exp["stay_min_days"] = max(2, min(30, args.stay_min))
            if args.stay_max is not None:
                exp["stay_max_days"] = max(exp.get("stay_min_days", 3), min(30, args.stay_max))
            cfg.setdefault("fixed", {})["default_trip_type"] = args.type
            save_config(cfg)
            print(f"行程模式已更新为: {args.type} ({exp.get('stay_min_days')}-{exp.get('stay_max_days')}天)")
            return 0
        if args.cfg_cmd == "add-explore":
            c_code, c_name, _ = resolve_city_with_online(args.to)
            dests = cfg.setdefault("explore", {}).setdefault("destinations", [])
            dests = [d for d in dests if normalize_city(d.get("code", ""))[0] != c_code]
            dests.append({"code": c_code, "name": c_name, "threshold": args.threshold})
            cfg["explore"]["destinations"] = dests
            save_config(cfg)
            print(f"已添加探索目的地: {c_name} ({c_code})")
            return 0
        if args.cfg_cmd == "remove-explore":
            c_code, _, _ = normalize_city(args.to)
            dests = cfg.setdefault("explore", {}).setdefault("destinations", [])
            cfg["explore"]["destinations"] = [
                d for d in dests if normalize_city(d.get("code", ""))[0] != c_code
            ]
            save_config(cfg)
            print(f"已移除探索目的地: {c_code}")
            return 0
        if args.cfg_cmd == "add-fixed":
            c_code, c_name, _ = resolve_city_with_online(args.to)
            fix = cfg.setdefault("fixed", {})
            routes = fix.setdefault("routes", [])
            rt_type = "oneway" if args.oneway else "roundtrip"
            ret_date = "" if args.oneway else args.return_date
            if rt_type == "roundtrip" and not ret_date:
                try:
                    stay = int(fix.get("default_stay_days", 4))
                    ret_date = (date.fromisoformat(args.date) + timedelta(days=stay)).isoformat()
                except ValueError:
                    ret_date = ""
            focus_up = args.focus_flight.upper()
            routes = [
                r
                for r in routes
                if not (
                    normalize_city(r.get("to", ""))[0] == c_code
                    and r.get("date") == args.date
                    and (r.get("return_date") or "") == ret_date
                    and bool(r.get("direct_only", False)) == bool(args.direct_only)
                    and (r.get("focus_flight") or "").upper() == focus_up
                )
            ]
            new_rt: Dict[str, Any] = {
                "to": c_code,
                "to_name": c_name,
                "date": args.date,
                "return_date": ret_date,
                "trip_type": rt_type,
                "cabin": "economy",
                "direct_only": bool(args.direct_only),
                "focus_flight": focus_up,
                "threshold": args.threshold,
            }
            if args.max_hours is not None:
                if args.max_hours < 0:
                    new_rt["max_duration_min"] = -1
                elif args.max_hours == 0:
                    new_rt["max_duration_min"] = 0
                else:
                    new_rt["max_duration_min"] = max(60, int(round(args.max_hours * 60)))
            routes.append(new_rt)
            fix["routes"] = routes
            save_config(cfg)
            print(f"已添加固定日期航线: {c_name} ({c_code}) {args.date}" + (f" ~ {ret_date}" if ret_date else " (单程)"))
            return 0
        if args.cfg_cmd == "set-fixed-duration":
            fix = cfg.setdefault("fixed", {})
            if args.unlimited:
                val = -1
            elif args.auto:
                val = 0
            elif args.max_minutes is not None:
                val = -1 if args.max_minutes < 0 else (0 if args.max_minutes == 0 else max(60, int(args.max_minutes)))
            elif args.max_hours is not None:
                val = -1 if args.max_hours < 0 else (0 if args.max_hours == 0 else max(60, int(round(args.max_hours * 60))))
            else:
                val = int(fix.get("max_duration_min", 0))
            fix["max_duration_min"] = val
            save_config(cfg)
            lbl = "智能防绕路" if val == 0 else ("不限时长" if val < 0 else f"≤ {val} 分钟 ({val / 60:.1f}h)")
            print(f"固定日期飞行时长上限已更新为: {lbl}")
            return 0
        if args.cfg_cmd == "remove-fixed":
            c_code, _, _ = normalize_city(args.to)
            routes = cfg.setdefault("fixed", {}).setdefault("routes", [])
            cfg["fixed"]["routes"] = [
                r
                for r in routes
                if not (
                    normalize_city(r.get("to", ""))[0] == c_code
                    and (not args.date or r.get("date") == args.date)
                )
            ]
            save_config(cfg)
            print(f"已移除固定日期航线: {c_code} {args.date}")
            return 0
        if args.cfg_cmd == "prune-expired":
            today_str = date.today().isoformat()
            routes = cfg.setdefault("fixed", {}).setdefault("routes", [])
            before = len(routes)
            cfg["fixed"]["routes"] = [r for r in routes if not (r.get("date") and str(r["date"]) < today_str)]
            save_config(cfg)
            print(f"已清理 {before - len(cfg['fixed']['routes'])} 条过期固定航线")
            return 0
        if args.cfg_cmd == "set-bargains":
            barg = cfg.setdefault("bargains", {})
            if args.enabled is not None:
                barg["enabled"] = bool(args.enabled)
            if args.scope is not None:
                barg["scope"] = args.scope
            if args.max_items is not None:
                barg["max_items"] = max(1, min(6, int(args.max_items)))
            if args.max_price_intl is not None:
                barg["max_price_intl"] = max(300.0, float(args.max_price_intl))
            if args.max_price_domestic is not None:
                barg["max_price_domestic"] = max(150.0, float(args.max_price_domestic))
            if args.min_discount is not None:
                barg["min_discount_pct"] = max(5.0, min(70.0, float(args.min_discount)))
            if args.verify_flyai is not None:
                barg["verify_flyai"] = bool(args.verify_flyai)
            save_config(cfg)
            print(json.dumps(barg, ensure_ascii=False, indent=2))
            return 0

    return 0


if __name__ == "__main__":
    sys.exit(main())
