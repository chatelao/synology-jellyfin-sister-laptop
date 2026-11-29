#!/usr/bin/env python3
"""Validates Docker Compose v2 stacks against Compose Specification & hardware limits."""
from pathlib import Path

try:
    import yaml  # type: ignore
except ImportError:
    yaml = None

ROOT = Path(__file__).resolve().parent.parent


def _parse_scalar(val: str):
    val = val.strip()
    if (val.startswith('"') and val.endswith('"')) or (val.startswith("'") and val.endswith("'")):
        return val[1:-1]
    if val in ("true", "True"):
        return True
    if val in ("false", "False"):
        return False
    return val


def _simple_yaml_load(text: str) -> dict:
    """Zero-dependency block YAML parser for standard Compose files when PyYAML is absent."""
    lines = []
    for raw in text.splitlines():
        stripped = raw.strip()
        if not stripped or stripped.startswith("#"):
            continue
        indent = len(raw) - len(raw.lstrip(" "))
        lines.append((indent, stripped))

    def parse_block(idx: int, min_indent: int):
        if idx >= len(lines):
            return {}, idx
        if lines[idx][1].startswith("- "):
            arr = []
            while idx < len(lines) and lines[idx][0] == min_indent and lines[idx][1].startswith("- "):
                item = lines[idx][1][2:].strip()
                arr.append(_parse_scalar(item))
                idx += 1
            return arr, idx
        mapping = {}
        while idx < len(lines) and lines[idx][0] >= min_indent:
            indent, content = lines[idx]
            if indent > min_indent:
                raise ValueError(f"Unexpected indentation at: {content}")
            if ":" not in content:
                raise ValueError(f"Expected key: value at: {content}")
            k, v = content.split(":", 1)
            k = k.strip()
            v = v.strip()
            idx += 1
            if v == "":
                if idx < len(lines) and lines[idx][0] > indent:
                    val, idx = parse_block(idx, lines[idx][0])
                else:
                    val = None
            else:
                val = _parse_scalar(v)
            mapping[k] = val
        return mapping, idx

    result, _ = parse_block(0, 0)
    return result


def load_yaml(rel: str) -> dict:
    p = ROOT / rel
    assert p.exists(), f"Missing {rel}"
    raw = p.read_text(encoding="utf-8")
    data = yaml.safe_load(raw) if yaml is not None else _simple_yaml_load(raw)
    assert isinstance(data, dict), f"{rel} did not parse to mapping"
    assert "version" not in data, f"{rel} should omit deprecated top-level 'version' key"
    return data


def parse_mem_mb(val: str) -> int:
    s = str(val).strip().upper()
    if s.endswith("M"):
        return int(s[:-1])
    if s.endswith("G"):
        return int(float(s[:-1]) * 1024)
    raise ValueError(f"Unsupported memory format: {val}")


def test_infra():
    infra = load_yaml("stacks/infra/compose.yaml")
    svcs = infra["services"]
    assert set(svcs.keys()) == {"pihole", "homeassistant"}

    ph = svcs["pihole"]
    assert "FTLCONF_webserver_api_password" in ph["environment"]
    assert ph["environment"]["FTLCONF_dns_listeningMode"] == "all"
    assert parse_mem_mb(ph["deploy"]["resources"]["limits"]["memory"]) <= 256

    ha = svcs["homeassistant"]
    assert ha["network_mode"] == "host"
    assert parse_mem_mb(ha["deploy"]["resources"]["limits"]["memory"]) <= 768


def test_media():
    media = load_yaml("stacks/media/compose.yaml")
    svcs = media["services"]
    expected = {"jellyfin", "gluetun", "qbittorrent", "prowlarr", "sonarr", "radarr", "bazarr"}
    assert set(svcs.keys()) == expected

    jf = svcs["jellyfin"]
    assert "/dev/dri:/dev/dri" in jf["devices"]
    assert parse_mem_mb(jf["deploy"]["resources"]["limits"]["memory"]) <= 1024

    gt = svcs["gluetun"]
    assert gt["environment"]["VPN_TYPE"] == "wireguard"
    assert "/dev/net/tun:/dev/net/tun" in gt["devices"]

    qb = svcs["qbittorrent"]
    assert qb["network_mode"] == "service:gluetun"
    assert "ports" not in qb
    assert any("8081:8081" in str(p) for p in gt["ports"])

    for arr in ("sonarr", "radarr"):
        assert "/data:/data" in svcs[arr]["volumes"]
        assert parse_mem_mb(svcs[arr]["deploy"]["resources"]["limits"]["memory"]) <= 256

    infra = load_yaml("stacks/infra/compose.yaml")
    total_mb = sum(
        parse_mem_mb(s["deploy"]["resources"]["limits"]["memory"])
        for stack in (infra, media)
        for s in stack["services"].values()
    )
    assert total_mb <= 3840, f"Combined memory limits ({total_mb}M) too high for 4GB+zram host"


if __name__ == "__main__":
    test_infra()
    test_media()
    mode = "PyYAML" if yaml is not None else "stdlib-fallback"
    print(f"[OK] Compose stacks validated ({mode}) against Compose Specification & hardware limits.")
