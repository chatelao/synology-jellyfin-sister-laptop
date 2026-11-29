#!/usr/bin/env python3
"""Minimal BEP-3 HTTP tracker + TCP peer seeder/client for CI/CD testing."""
import argparse
import hashlib
import http.server
import json
import signal
import socket
import socketserver
import struct
import threading
import time
import urllib.parse
import urllib.request
from pathlib import Path


def bencode(obj) -> bytes:
    if isinstance(obj, int):
        return f"i{obj}e".encode("ascii")
    if isinstance(obj, bytes):
        return f"{len(obj)}:".encode("ascii") + obj
    if isinstance(obj, str):
        raw = obj.encode("utf-8")
        return f"{len(raw)}:".encode("ascii") + raw
    if isinstance(obj, list):
        return b"l" + b"".join(bencode(x) for x in obj) + b"e"
    if isinstance(obj, dict):
        items = sorted(
            ((k.encode("utf-8") if isinstance(k, str) else k), v)
            for k, v in obj.items()
        )
        return b"d" + b"".join(bencode(k) + bencode(v) for k, v in items) + b"e"
    raise TypeError(f"Unsupported bencode type: {type(obj)}")


def bdecode(data: bytes, idx: int = 0):
    ch = data[idx : idx + 1]
    if ch == b"i":
        end = data.index(b"e", idx + 1)
        return int(data[idx + 1 : end]), end + 1
    if ch == b"l":
        idx += 1
        arr = []
        while data[idx : idx + 1] != b"e":
            val, idx = bdecode(data, idx)
            arr.append(val)
        return arr, idx + 1
    if ch == b"d":
        idx += 1
        d = {}
        while data[idx : idx + 1] != b"e":
            k, idx = bdecode(data, idx)
            v, idx = bdecode(data, idx)
            d[k] = v
        return d, idx + 1
    if ch.isdigit():
        colon = data.index(b":", idx)
        length = int(data[idx:colon])
        start = colon + 1
        end = start + length
        return data[start:end], end
    raise ValueError(f"Invalid bencode token at {idx}: {ch!r}")


def build_torrent(file_path: Path, announce_url: str, piece_length: int = 16384):
    raw = file_path.read_bytes()
    pieces = bytearray()
    for off in range(0, len(raw), piece_length):
        pieces.extend(hashlib.sha1(raw[off : off + piece_length]).digest())
    info_dict = {
        "name": file_path.name,
        "piece length": piece_length,
        "pieces": bytes(pieces),
        "length": len(raw),
    }
    info_hash = hashlib.sha1(bencode(info_dict)).digest()
    return bencode({"announce": announce_url, "info": info_dict}), info_hash, len(raw)


class ThreadedTCPServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
    allow_reuse_address = True
    daemon_threads = True


def serve_minimal_bittorrent(
    payload_file: Path,
    meta_out: Path,
    ready_file: Path | None,
    stop_event: threading.Event,
    host: str = "127.0.0.1",
    tracker_port: int = 0,
    peer_port: int = 0,
    piece_length: int = 16384,
):
    data = payload_file.read_bytes()
    total_len = len(data)
    num_pieces = max(1, (total_len + piece_length - 1) // piece_length)

    def handle_peer(conn: socket.socket, _addr):
        with conn:
            conn.settimeout(5.0)
            try:
                hs = conn.recv(68)
                if len(hs) < 68 or hs[0] != 19 or hs[1:20] != b"BitTorrent protocol":
                    return
                peer_id = b"-MB0014-CI_CD_SEEDER01"[:20]
                conn.sendall(bytes([19]) + b"BitTorrent protocol" + (b"\x00" * 8) + info_hash + peer_id)

                bitfield_len = (num_pieces + 7) // 8
                bf = bytearray(bitfield_len)
                for p in range(num_pieces):
                    bf[p // 8] |= 1 << (7 - (p % 8))
                conn.sendall(struct.pack("!IB", 1 + bitfield_len, 5) + bytes(bf))
                conn.sendall(struct.pack("!IB", 1, 1))  # UNCHOKE

                while not stop_event.is_set():
                    hdr = conn.recv(4)
                    if not hdr or len(hdr) < 4:
                        break
                    msg_len = struct.unpack("!I", hdr)[0]
                    if msg_len == 0:
                        continue
                    body = bytearray()
                    while len(body) < msg_len:
                        chunk = conn.recv(msg_len - len(body))
                        if not chunk:
                            break
                        body.extend(chunk)
                    if len(body) < msg_len:
                        break
                    if body[0] == 6 and len(body) >= 13:
                        idx, begin, length = struct.unpack("!III", body[1:13])
                        block = data[idx * piece_length + begin : idx * piece_length + begin + length]
                        conn.sendall(struct.pack("!IBII", 9 + len(block), 7, idx, begin) + block)
            except OSError:
                return

    class PeerHandler(socketserver.BaseRequestHandler):
        def handle(self):
            handle_peer(self.request, self.client_address)

    peer_srv = ThreadedTCPServer((host, peer_port), PeerHandler)
    actual_peer_port = peer_srv.server_address[1]
    threading.Thread(target=peer_srv.serve_forever, daemon=True).start()

    class TrackerHandler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            parsed = urllib.parse.urlparse(self.path)
            if parsed.path != "/announce":
                self.send_response(404)
                self.end_headers()
                return
            qs_map = dict(urllib.parse.parse_qsl(parsed.query, keep_blank_values=True, encoding="latin1"))
            req_ih = qs_map.get("info_hash", "")
            if isinstance(req_ih, str):
                req_ih = req_ih.encode("latin1")
            if req_ih and req_ih != info_hash:
                resp = bencode({"failure reason": "unknown info_hash"})
            else:
                resp = bencode({
                    "interval": 30,
                    "complete": 1,
                    "incomplete": 0,
                    "peers": [{"peer id": "-MB0014-CI_CD_SEEDER01", "ip": host, "port": actual_peer_port}],
                })
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.send_header("Content-Length", str(len(resp)))
            self.end_headers()
            self.wfile.write(resp)

        def log_message(self, _fmt, *_args):
            return

    tracker_srv = http.server.ThreadingHTTPServer((host, tracker_port), TrackerHandler)
    actual_tracker_port = tracker_srv.server_address[1]
    threading.Thread(target=tracker_srv.serve_forever, daemon=True).start()

    announce_url = f"http://{host}:{actual_tracker_port}/announce"
    torrent_bytes, info_hash, _ = build_torrent(payload_file, announce_url, piece_length=piece_length)
    torrent_path = meta_out.with_suffix(".torrent")
    torrent_path.write_bytes(torrent_bytes)

    meta_out.write_text(json.dumps({
        "host": host,
        "tracker_url": announce_url,
        "tracker_port": actual_tracker_port,
        "peer_port": actual_peer_port,
        "torrent_file": str(torrent_path),
        "info_hash_hex": info_hash.hex(),
        "total_bytes": total_len,
        "num_pieces": num_pieces,
        "piece_length": piece_length,
    }, indent=2), encoding="utf-8")
    if ready_file is not None:
        ready_file.write_text("READY\n", encoding="utf-8")

    try:
        while not stop_event.is_set():
            time.sleep(0.1)
    finally:
        tracker_srv.shutdown()
        tracker_srv.server_close()
        peer_srv.shutdown()
        peer_srv.server_close()


def download_from_minimal_bittorrent(torrent_path: Path, out_file: Path, timeout_sec: float = 10.0) -> dict:
    meta, _ = bdecode(torrent_path.read_bytes())
    announce = meta[b"announce"].decode("utf-8")
    info = meta[b"info"]
    info_hash = hashlib.sha1(bencode(info)).digest()
    total_len = int(info[b"length"])
    piece_length = int(info[b"piece length"])
    pieces_hashes = info[b"pieces"]
    num_pieces = max(1, (total_len + piece_length - 1) // piece_length)
    out_name = info[b"name"].decode("utf-8")

    query = urllib.parse.urlencode({
        "info_hash": info_hash,
        "peer_id": b"-CL0014-CI_CD_CLIENT01"[:20],
        "port": 6881,
        "uploaded": 0,
        "downloaded": 0,
        "left": total_len,
        "compact": 0,
    })
    sep = "&" if "?" in announce else "?"
    with urllib.request.urlopen(f"{announce}{sep}{query}", timeout=timeout_sec) as resp:
        tracker_resp, _ = bdecode(resp.read())

    peers = tracker_resp.get(b"peers", [])
    assert peers, f"Tracker returned no peers: {tracker_resp}"
    peer_ip = peers[0][b"ip"].decode("utf-8")
    peer_port = int(peers[0][b"port"])

    assembled = bytearray()
    with socket.create_connection((peer_ip, peer_port), timeout=timeout_sec) as sock:
        sock.settimeout(timeout_sec)
        sock.sendall(bytes([19]) + b"BitTorrent protocol" + (b"\x00" * 8) + info_hash + (b"-CL0014-CI_CD_CLIENT01"[:20]))
        resp_hs = sock.recv(68)
        assert len(resp_hs) == 68 and resp_hs[1:20] == b"BitTorrent protocol" and resp_hs[28:48] == info_hash
        sock.sendall(struct.pack("!IB", 1, 2))  # INTERESTED

        unchoked = False
        for p_idx in range(num_pieces):
            p_start = p_idx * piece_length
            p_len = min(piece_length, total_len - p_start)
            expected_hash = pieces_hashes[p_idx * 20 : (p_idx + 1) * 20]
            piece_buf = bytearray()

            while len(piece_buf) < p_len:
                if not unchoked:
                    hdr = sock.recv(4)
                    m_len = struct.unpack("!I", hdr)[0]
                    body = sock.recv(m_len) if m_len > 0 else b""
                    if m_len >= 1 and body[0] == 1:
                        unchoked = True
                    continue

                req_len = min(16384, p_len - len(piece_buf))
                sock.sendall(struct.pack("!IBIII", 13, 6, p_idx, len(piece_buf), req_len))
                hdr = sock.recv(4)
                m_len = struct.unpack("!I", hdr)[0]
                body = bytearray()
                while len(body) < m_len:
                    chunk = sock.recv(m_len - len(body))
                    assert chunk, "Unexpected EOF reading piece payload"
                    body.extend(chunk)
                if body and body[0] == 7:
                    _, block = struct.unpack("!II", body[1:9]), body[9:]
                    piece_buf.extend(block)

            assert hashlib.sha1(bytes(piece_buf)).digest() == expected_hash, f"SHA-1 mismatch on piece {p_idx}"
            assembled.extend(piece_buf)

    assert len(assembled) == total_len
    out_file.parent.mkdir(parents=True, exist_ok=True)
    out_file.write_bytes(bytes(assembled))
    return {
        "torrent_name": out_name,
        "info_hash_hex": info_hash.hex(),
        "bytes_transferred": len(assembled),
        "pieces_verified": num_pieces,
        "sha256": hashlib.sha256(bytes(assembled)).hexdigest(),
    }


def main():
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="cmd", required=True)
    p_seed = sub.add_parser("seed")
    p_seed.add_argument("--file", required=True)
    p_seed.add_argument("--meta-out", required=True)
    p_seed.add_argument("--ready-file", default="")
    p_seed.add_argument("--host", default="127.0.0.1")
    p_seed.add_argument("--tracker-port", type=int, default=0)
    p_seed.add_argument("--peer-port", type=int, default=0)
    p_seed.add_argument("--piece-length", type=int, default=16384)

    p_dl = sub.add_parser("download")
    p_dl.add_argument("--torrent", required=True)
    p_dl.add_argument("--out-file", required=True)
    p_dl.add_argument("--result-out", default="")

    args = parser.parse_args()
    if args.cmd == "seed":
        stop_event = threading.Event()
        signal.signal(signal.SIGTERM, lambda *_: stop_event.set())
        signal.signal(signal.SIGINT, lambda *_: stop_event.set())
        serve_minimal_bittorrent(
            Path(args.file), Path(args.meta_out),
            Path(args.ready_file) if args.ready_file else None,
            stop_event, args.host, args.tracker_port, args.peer_port, args.piece_length,
        )
    else:
        res = download_from_minimal_bittorrent(Path(args.torrent), Path(args.out_file))
        if args.result_out:
            Path(args.result_out).write_text(json.dumps(res, indent=2), encoding="utf-8")
        print(json.dumps(res, indent=2))


if __name__ == "__main__":
    main()
