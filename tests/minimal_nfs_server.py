#!/usr/bin/env python3
"""Minimal real NFSv3 (RFC 1813) + MOUNT v3 + PORTMAP v2 server over TCP for CI/CD testing."""
import argparse
import errno
import json
import os
import signal
import socket
import socketserver
import stat
import struct
import threading
import time
from pathlib import Path

# RPC constants
RPC_CALL = 0
RPC_REPLY = 1
MSG_ACCEPTED = 0
SUCCESS = 0
PROG_UNAVAIL = 1
PROC_UNAVAIL = 2
GARBAGE_ARGS = 4

# Program numbers
PMAP_PROG = 100000
PMAP_VERS = 2
PMAP_PROC_GETPORT = 3

NFS_PROG = 100003
NFS_VERS = 3
NFSPROC3_NULL = 0
NFSPROC3_GETATTR = 1
NFSPROC3_SETATTR = 2
NFSPROC3_LOOKUP = 3
NFSPROC3_ACCESS = 4
NFSPROC3_READLINK = 5
NFSPROC3_READ = 6
NFSPROC3_WRITE = 7
NFSPROC3_CREATE = 8
NFSPROC3_MKDIR = 9
NFSPROC3_REMOVE = 10
NFSPROC3_RMDIR = 11
NFSPROC3_READDIR = 18
NFSPROC3_FSSTAT = 18
NFSPROC3_COMMIT = 21

MOUNT_PROG = 100005
MOUNT_VERS = 3
MOUNTPROC3_NULL = 0
MOUNTPROC3_MNT = 1
MOUNTPROC3_UMNT = 3

# NFSv3 status codes (RFC 1813)
NFS3_OK = 0
NFS3ERR_PERM = 1
NFS3ERR_NOENT = 2
NFS3ERR_IO = 5
NFS3ERR_ACCES = 13
NFS3ERR_EXIST = 17
NFS3ERR_NOTDIR = 20
NFS3ERR_ISDIR = 21
NFS3ERR_INVAL = 22
NFS3ERR_FBIG = 27
NFS3ERR_NOSPC = 28
NFS3ERR_ROFS = 30
NFS3ERR_NAMETOOLONG = 63
NFS3ERR_NOTEMPTY = 66

# NFSv3 file types
NF3REG = 1
NF3DIR = 2
NF3LNK = 5

# ACCESS bits
ACCESS3_READ = 0x0001
ACCESS3_LOOKUP = 0x0002
ACCESS3_MODIFY = 0x0004
ACCESS3_EXTEND = 0x0008
ACCESS3_DELETE = 0x0010
ACCESS3_EXECUTE = 0x0020


def align4(n: int) -> int:
    return (n + 3) & ~3


def pack_xdr_str(s: bytes | str) -> bytes:
    raw = s.encode("utf-8") if isinstance(s, str) else s
    pad = b"\x00" * (align4(len(raw)) - len(raw))
    return struct.pack("!I", len(raw)) + raw + pad


def unpack_xdr_str(buf: bytes, off: int) -> tuple[bytes, int]:
    if off + 4 > len(buf):
        raise ValueError("Short XDR string length")
    length = struct.unpack("!I", buf[off : off + 4])[0]
    off += 4
    if off + length > len(buf):
        raise ValueError("Short XDR string data")
    data = buf[off : off + length]
    off = align4(off + length)
    return data, off


def pack_xdr_opaque(data: bytes) -> bytes:
    pad = b"\x00" * (align4(len(data)) - len(data))
    return struct.pack("!I", len(data)) + data + pad


def unpack_xdr_opaque(buf: bytes, off: int) -> tuple[bytes, int]:
    if off + 4 > len(buf):
        raise ValueError("Short XDR opaque length")
    length = struct.unpack("!I", buf[off : off + 4])[0]
    off += 4
    if off + length > len(buf):
        raise ValueError("Short XDR opaque data")
    data = buf[off : off + length]
    off = align4(off + length)
    return data, off


def errno_to_nfs3(exc: OSError) -> int:
    mapping = {
        errno.EPERM: NFS3ERR_PERM,
        errno.ENOENT: NFS3ERR_NOENT,
        errno.EIO: NFS3ERR_IO,
        errno.EACCES: NFS3ERR_ACCES,
        errno.EEXIST: NFS3ERR_EXIST,
        errno.ENOTDIR: NFS3ERR_NOTDIR,
        errno.EISDIR: NFS3ERR_ISDIR,
        errno.EINVAL: NFS3ERR_INVAL,
        errno.EFBIG: NFS3ERR_FBIG,
        errno.ENOSPC: NFS3ERR_NOSPC,
        errno.EROFS: NFS3ERR_ROFS,
        errno.ENAMETOOLONG: NFS3ERR_NAMETOOLONG,
        errno.ENOTEMPTY: NFS3ERR_NOTEMPTY,
    }
    return mapping.get(exc.errno or errno.EIO, NFS3ERR_IO)


class NFSv3Store:
    def __init__(self, export_root: Path):
        self.export_root = export_root.resolve()
        self.export_root.mkdir(parents=True, exist_ok=True)
        self._lock = threading.RLock()
        self._id_to_path: dict[int, Path] = {}
        self._path_to_id: dict[Path, int] = {}
        self._next_id = 1
        self._register_locked(self.export_root)
        self._scan_existing_locked(self.export_root)

    def _register_locked(self, p: Path) -> int:
        rp = p.resolve()
        if rp in self._path_to_id:
            return self._path_to_id[rp]
        fid = self._next_id
        self._next_id += 1
        self._path_to_id[rp] = fid
        self._id_to_path[fid] = rp
        return fid

    def _scan_existing_locked(self, base: Path):
        for root, dirs, files in os.walk(base):
            for name in dirs + files:
                self._register_locked(Path(root) / name)

    def root_handle(self) -> bytes:
        with self._lock:
            fid = self._register_locked(self.export_root)
            return struct.pack("!Q", fid)

    def handle_for(self, p: Path) -> bytes:
        with self._lock:
            fid = self._register_locked(p)
            return struct.pack("!Q", fid)

    def resolve_handle(self, fh: bytes) -> Path | None:
        if len(fh) != 8:
            return None
        fid = struct.unpack("!Q", fh)[0]
        with self._lock:
            p = self._id_to_path.get(fid)
            if p is None:
                return None
            # Ensure path remains inside export_root
            try:
                p.resolve().relative_to(self.export_root)
            except ValueError:
                return None
            return p

    def pack_fattr3(self, p: Path) -> bytes:
        st = p.lstat()
        mode = st.st_mode
        if stat.S_ISLNK(mode):
            ftype = NF3LNK
        elif stat.S_ISDIR(mode):
            ftype = NF3DIR
        else:
            ftype = NF3REG
        rdev_major = os.major(st.st_rdev) if stat.S_ISCHR(mode) or stat.S_ISBLK(mode) else 0
        rdev_minor = os.minor(st.st_rdev) if stat.S_ISCHR(mode) or stat.S_ISBLK(mode) else 0
        atime_sec = int(st.st_atime)
        atime_nsec = int((st.st_atime - atime_sec) * 1e9)
        mtime_sec = int(st.st_mtime)
        mtime_nsec = int((st.st_mtime - mtime_sec) * 1e9)
        ctime_sec = int(st.st_ctime)
        ctime_nsec = int((st.st_ctime - ctime_sec) * 1e9)
        fileid = self._path_to_id.get(p.resolve(), st.st_ino)
        return struct.pack(
            "!IIIIIQQIIIII",
            ftype,
            stat.S_IMODE(mode),
            st.st_nlink,
            st.st_uid,
            st.st_gid,
            st.st_size,
            st.st_blocks * 512,
            rdev_major,
            rdev_minor,
            st.st_dev,
            fileid,
            atime_sec,
        ) + struct.pack(
            "!IIIII",
            atime_nsec,
            mtime_sec,
            mtime_nsec,
            ctime_sec,
            ctime_nsec,
        )

    def pack_wcc_data(self, p: Path | None) -> bytes:
        # pre_op_attr (attributes_follow = FALSE) + post_op_attr
        if p is None or not p.exists():
            return struct.pack("!II", 0, 0)
        try:
            return struct.pack("!II", 0, 1) + self.pack_fattr3(p)
        except OSError:
            return struct.pack("!II", 0, 0)


class ThreadedTCPServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
    allow_reuse_address = True
    daemon_threads = True


def serve_minimal_nfs(
    export_dir: Path,
    meta_out: Path,
    ready_file: Path | None,
    stop_event: threading.Event,
    host: str = "127.0.0.1",
    nfs_port: int = 0,
):
    store = NFSv3Store(export_dir)
    export_resolved = str(store.export_root)

    def rpc_reply_ok(xid: int, body: bytes) -> bytes:
        # reply_stat = MSG_ACCEPTED (0), verf = AUTH_NONE (0, len 0), accept_stat = SUCCESS (0)
        return struct.pack("!IIII", xid, RPC_REPLY, MSG_ACCEPTED, 0) + struct.pack("!II", 0, SUCCESS) + body

    def rpc_reply_err(xid: int, accept_stat: int) -> bytes:
        return struct.pack("!IIII", xid, RPC_REPLY, MSG_ACCEPTED, 0) + struct.pack("!II", 0, accept_stat)

    def handle_mount(proc: int, args: bytes, xid: int) -> bytes:
        if proc == MOUNTPROC3_NULL:
            return rpc_reply_ok(xid, b"")
        if proc == MOUNTPROC3_MNT:
            dirpath_raw, _ = unpack_xdr_str(args, 0)
            req_path = os.path.normpath(dirpath_raw.decode("utf-8", errors="replace"))
            exp_norm = os.path.normpath(export_resolved)
            if req_path != exp_norm and not req_path.startswith(exp_norm + "/"):
                return rpc_reply_ok(xid, struct.pack("!I", NFS3ERR_NOENT))
            fh = store.root_handle()
            # mountstat3 (0 = MNT3_OK) + fhandle3 + auth_flavors (count=1, flavor=1 AUTH_UNIX)
            return rpc_reply_ok(xid, struct.pack("!I", 0) + pack_xdr_opaque(fh) + struct.pack("!II", 1, 1))
        if proc == MOUNTPROC3_UMNT:
            return rpc_reply_ok(xid, b"")
        return rpc_reply_err(xid, PROC_UNAVAIL)

    def handle_nfs3(proc: int, args: bytes, xid: int) -> bytes:
        if proc == NFSPROC3_NULL:
            return rpc_reply_ok(xid, b"")

        if proc == NFSPROC3_GETATTR:
            fh, _ = unpack_xdr_opaque(args, 0)
            p = store.resolve_handle(fh)
            if p is None or not p.exists():
                return rpc_reply_ok(xid, struct.pack("!I", NFS3ERR_NOENT))
            try:
                attr = store.pack_fattr3(p)
                return rpc_reply_ok(xid, struct.pack("!I", NFS3_OK) + attr)
            except OSError as e:
                return rpc_reply_ok(xid, struct.pack("!I", errno_to_nfs3(e)))

        if proc == NFSPROC3_SETATTR:
            fh, off = unpack_xdr_opaque(args, 0)
            p = store.resolve_handle(fh)
            if p is None or not p.exists():
                return rpc_reply_ok(xid, struct.pack("!I", NFS3ERR_NOENT))
            # sattr3: mode, uid, gid, size, atime, mtime
            try:
                mode_set = struct.unpack("!I", args[off : off + 4])[0]
                off += 4
                if mode_set:
                    mode_val = struct.unpack("!I", args[off : off + 4])[0]
                    os.chmod(p, mode_val)
                    off += 4
                uid_set = struct.unpack("!I", args[off : off + 4])[0]
                off += 4
                if uid_set:
                    off += 4
                gid_set = struct.unpack("!I", args[off : off + 4])[0]
                off += 4
                if gid_set:
                    off += 4
                size_set = struct.unpack("!I", args[off : off + 4])[0]
                off += 4
                if size_set:
                    new_sz = struct.unpack("!Q", args[off : off + 8])[0]
                    os.truncate(p, new_sz)
                    off += 8
                atime_how = struct.unpack("!I", args[off : off + 4])[0]
                off += 4
                if atime_how == 2:
                    off += 8
                mtime_how = struct.unpack("!I", args[off : off + 4])[0]
                off += 4
                if mtime_how == 2:
                    off += 8
                return rpc_reply_ok(xid, struct.pack("!I", NFS3_OK) + store.pack_wcc_data(p))
            except OSError as e:
                return rpc_reply_ok(xid, struct.pack("!I", errno_to_nfs3(e)) + store.pack_wcc_data(p))

        if proc == NFSPROC3_LOOKUP:
            fh, off = unpack_xdr_opaque(args, 0)
            name_raw, _ = unpack_xdr_str(args, off)
            parent = store.resolve_handle(fh)
            if parent is None or not parent.is_dir():
                return rpc_reply_ok(xid, struct.pack("!II", NFS3ERR_NOENT, 0))
            name = name_raw.decode("utf-8", errors="replace")
            target = parent / name
            if not target.exists():
                return rpc_reply_ok(
                    xid,
                    struct.pack("!II", NFS3ERR_NOENT, 1) + store.pack_fattr3(parent),
                )
            try:
                child_fh = store.handle_for(target)
                child_attr = store.pack_fattr3(target)
                parent_attr = store.pack_fattr3(parent)
                return rpc_reply_ok(
                    xid,
                    struct.pack("!I", NFS3_OK)
                    + pack_xdr_opaque(child_fh)
                    + struct.pack("!I", 1)
                    + child_attr
                    + struct.pack("!I", 1)
                    + parent_attr,
                )
            except OSError as e:
                return rpc_reply_ok(xid, struct.pack("!II", errno_to_nfs3(e), 0))

        if proc == NFSPROC3_ACCESS:
            fh, off = unpack_xdr_opaque(args, 0)
            req_acc = struct.unpack("!I", args[off : off + 4])[0]
            p = store.resolve_handle(fh)
            if p is None or not p.exists():
                return rpc_reply_ok(xid, struct.pack("!II", NFS3ERR_NOENT, 0))
            granted = req_acc & (
                ACCESS3_READ | ACCESS3_LOOKUP | ACCESS3_MODIFY | ACCESS3_EXTEND | ACCESS3_DELETE | ACCESS3_EXECUTE
            )
            return rpc_reply_ok(
                xid,
                struct.pack("!III", NFS3_OK, 1) + store.pack_fattr3(p) + struct.pack("!I", granted),
            )

        if proc == NFSPROC3_READ:
            fh, off = unpack_xdr_opaque(args, 0)
            read_off, count = struct.unpack("!QI", args[off : off + 12])
            p = store.resolve_handle(fh)
            if p is None or not p.exists():
                return rpc_reply_ok(xid, struct.pack("!II", NFS3ERR_NOENT, 0))
            try:
                with open(p, "rb") as f:
                    f.seek(read_off)
                    chunk = f.read(min(count, 1048576))
                eof = 1 if (read_off + len(chunk) >= p.stat().st_size) else 0
                return rpc_reply_ok(
                    xid,
                    struct.pack("!III", NFS3_OK, 1)
                    + store.pack_fattr3(p)
                    + struct.pack("!II", len(chunk), eof)
                    + pack_xdr_opaque(chunk),
                )
            except OSError as e:
                return rpc_reply_ok(xid, struct.pack("!II", errno_to_nfs3(e), 0))

        if proc == NFSPROC3_WRITE:
            fh, off = unpack_xdr_opaque(args, 0)
            write_off, count, stable = struct.unpack("!QII", args[off : off + 16])
            data_bytes, _ = unpack_xdr_opaque(args, off + 16)
            p = store.resolve_handle(fh)
            if p is None:
                return rpc_reply_ok(xid, struct.pack("!I", NFS3ERR_NOENT) + store.pack_wcc_data(None))
            try:
                mode = "r+b" if p.exists() else "wb"
                with open(p, mode) as f:
                    f.seek(write_off)
                    f.write(data_bytes[:count])
                    f.flush()
                written = min(count, len(data_bytes))
                # committed = FILE_SYNC (2)
                return rpc_reply_ok(
                    xid,
                    struct.pack("!I", NFS3_OK)
                    + store.pack_wcc_data(p)
                    + struct.pack("!II", written, 2)
                    + struct.pack("!Q", 0x5245414C4E465333),
                )
            except OSError as e:
                return rpc_reply_ok(xid, struct.pack("!I", errno_to_nfs3(e)) + store.pack_wcc_data(p))

        if proc == NFSPROC3_CREATE:
            fh, off = unpack_xdr_opaque(args, 0)
            name_raw, off = unpack_xdr_str(args, off)
            mode_how = struct.unpack("!I", args[off : off + 4])[0]
            parent = store.resolve_handle(fh)
            if parent is None or not parent.is_dir():
                return rpc_reply_ok(xid, struct.pack("!I", NFS3ERR_NOENT) + store.pack_wcc_data(None))
            target = parent / name_raw.decode("utf-8", errors="replace")
            try:
                if mode_how == 1 and target.exists():
                    return rpc_reply_ok(xid, struct.pack("!I", NFS3ERR_EXIST) + store.pack_wcc_data(parent))
                if not target.exists():
                    target.touch()
                child_fh = store.handle_for(target)
                return rpc_reply_ok(
                    xid,
                    struct.pack("!II", NFS3_OK, 1)
                    + pack_xdr_opaque(child_fh)
                    + struct.pack("!I", 1)
                    + store.pack_fattr3(target)
                    + store.pack_wcc_data(parent),
                )
            except OSError as e:
                return rpc_reply_ok(xid, struct.pack("!I", errno_to_nfs3(e)) + store.pack_wcc_data(parent))

        if proc == NFSPROC3_MKDIR:
            fh, off = unpack_xdr_opaque(args, 0)
            name_raw, _ = unpack_xdr_str(args, off)
            parent = store.resolve_handle(fh)
            if parent is None or not parent.is_dir():
                return rpc_reply_ok(xid, struct.pack("!I", NFS3ERR_NOENT) + store.pack_wcc_data(None))
            target = parent / name_raw.decode("utf-8", errors="replace")
            try:
                target.mkdir(mode=0o755, exist_ok=False)
                child_fh = store.handle_for(target)
                return rpc_reply_ok(
                    xid,
                    struct.pack("!II", NFS3_OK, 1)
                    + pack_xdr_opaque(child_fh)
                    + struct.pack("!I", 1)
                    + store.pack_fattr3(target)
                    + store.pack_wcc_data(parent),
                )
            except OSError as e:
                return rpc_reply_ok(xid, struct.pack("!I", errno_to_nfs3(e)) + store.pack_wcc_data(parent))

        if proc == NFSPROC3_REMOVE:
            fh, off = unpack_xdr_opaque(args, 0)
            name_raw, _ = unpack_xdr_str(args, off)
            parent = store.resolve_handle(fh)
            if parent is None or not parent.is_dir():
                return rpc_reply_ok(xid, struct.pack("!I", NFS3ERR_NOENT) + store.pack_wcc_data(None))
            target = parent / name_raw.decode("utf-8", errors="replace")
            try:
                target.unlink()
                return rpc_reply_ok(xid, struct.pack("!I", NFS3_OK) + store.pack_wcc_data(parent))
            except OSError as e:
                return rpc_reply_ok(xid, struct.pack("!I", errno_to_nfs3(e)) + store.pack_wcc_data(parent))

        if proc == NFSPROC3_RMDIR:
            fh, off = unpack_xdr_opaque(args, 0)
            name_raw, _ = unpack_xdr_str(args, off)
            parent = store.resolve_handle(fh)
            if parent is None or not parent.is_dir():
                return rpc_reply_ok(xid, struct.pack("!I", NFS3ERR_NOENT) + store.pack_wcc_data(None))
            target = parent / name_raw.decode("utf-8", errors="replace")
            try:
                target.rmdir()
                return rpc_reply_ok(xid, struct.pack("!I", NFS3_OK) + store.pack_wcc_data(parent))
            except OSError as e:
                return rpc_reply_ok(xid, struct.pack("!I", errno_to_nfs3(e)) + store.pack_wcc_data(parent))

        if proc == NFSPROC3_READDIR:
            fh, off = unpack_xdr_opaque(args, 0)
            cookie, cookieverf, count = struct.unpack("!QQI", args[off : off + 20])
            p = store.resolve_handle(fh)
            if p is None or not p.is_dir():
                return rpc_reply_ok(xid, struct.pack("!II", NFS3ERR_NOENT, 0))
            entries = []
            try:
                names = sorted(os.listdir(p))
                for idx, n in enumerate(names, start=1):
                    if idx <= cookie:
                        continue
                    child = p / n
                    fid = store._register_locked(child)
                    entries.append(
                        struct.pack("!I", 1)
                        + struct.pack("!Q", fid)
                        + pack_xdr_str(n)
                        + struct.pack("!Q", idx)
                    )
                body = (
                    struct.pack("!II", NFS3_OK, 1)
                    + store.pack_fattr3(p)
                    + struct.pack("!Q", 0)
                    + b"".join(entries)
                    + struct.pack("!II", 0, 1)
                )
                return rpc_reply_ok(xid, body)
            except OSError as e:
                return rpc_reply_ok(xid, struct.pack("!II", errno_to_nfs3(e), 0))

        if proc == NFSPROC3_COMMIT:
            fh, _ = unpack_xdr_opaque(args, 0)
            p = store.resolve_handle(fh)
            if p is None or not p.exists():
                return rpc_reply_ok(xid, struct.pack("!I", NFS3ERR_NOENT) + store.pack_wcc_data(None))
            return rpc_reply_ok(
                xid,
                struct.pack("!I", NFS3_OK) + store.pack_wcc_data(p) + struct.pack("!Q", 0x5245414C4E465333),
            )

        return rpc_reply_err(xid, PROC_UNAVAIL)

    def dispatch_rpc(msg: bytes, actual_nfs_port: int) -> bytes:
        if len(msg) < 24:
            raise ValueError("Truncated RPC message")
        xid, mtype, rpcvers, prog, vers, proc = struct.unpack("!IIIIII", msg[:24])
        if mtype != RPC_CALL:
            raise ValueError("Expected RPC CALL")
        cred_len = struct.unpack("!I", msg[28:32])[0]
        off = 32 + align4(cred_len)
        verf_len = struct.unpack("!I", msg[off : off + 4])[0]
        off = off + 4 + align4(verf_len)
        args = msg[off:]

        if prog == PMAP_PROG and vers == PMAP_VERS:
            if proc == PMAP_PROC_GETPORT and len(args) >= 16:
                q_prog, q_vers, q_prot, _ = struct.unpack("!IIII", args[:16])
                port_out = actual_nfs_port if q_prog in (NFS_PROG, MOUNT_PROG) else 0
                return rpc_reply_ok(xid, struct.pack("!I", port_out))
            return rpc_reply_ok(xid, struct.pack("!I", 0))
        if prog == MOUNT_PROG and vers == MOUNT_VERS:
            return handle_mount(proc, args, xid)
        if prog == NFS_PROG and vers == NFS_VERS:
            return handle_nfs3(proc, args, xid)
        return rpc_reply_err(xid, PROG_UNAVAIL)

    class NFSTCPHandler(socketserver.BaseRequestHandler):
        def handle(self):
            self.request.settimeout(10.0)
            while not stop_event.is_set():
                try:
                    frag_hdr = self.request.recv(4)
                except OSError:
                    break
                if not frag_hdr or len(frag_hdr) < 4:
                    break
                hdr_val = struct.unpack("!I", frag_hdr)[0]
                is_last = bool(hdr_val & 0x80000000)
                frag_len = hdr_val & 0x7FFFFFFF
                payload = bytearray()
                while len(payload) < frag_len:
                    try:
                        chunk = self.request.recv(frag_len - len(payload))
                    except OSError:
                        chunk = b""
                    if not chunk:
                        break
                    payload.extend(chunk)
                if len(payload) < frag_len:
                    break
                if is_last:
                    try:
                        resp = dispatch_rpc(bytes(payload), actual_port)
                        framed = struct.pack("!I", 0x80000000 | len(resp)) + resp
                        self.request.sendall(framed)
                    except Exception:
                        break

    srv = ThreadedTCPServer((host, nfs_port), NFSTCPHandler)
    actual_port = srv.server_address[1]
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()

    info = {
        "host": host,
        "nfs_port": actual_port,
        "export_dir": export_resolved,
        "mount_cmd_example": f"mount -t nfs -o vers=3,nolock,tcp,port={actual_port},mountport={actual_port} {host}:{export_resolved} /mnt/nfs",
    }
    meta_out.write_text(json.dumps(info, indent=2), encoding="utf-8")
    if ready_file is not None:
        ready_file.write_text("READY\n", encoding="utf-8")

    try:
        while not stop_event.is_set():
            time.sleep(0.1)
    finally:
        srv.shutdown()
        srv.server_close()


def main():
    parser = argparse.ArgumentParser(description="Minimal real NFSv3 server for CI/CD testing")
    parser.add_argument("--export-dir", required=True)
    parser.add_argument("--meta-out", required=True)
    parser.add_argument("--ready-file", default="")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=0)
    args = parser.parse_args()

    stop_event = threading.Event()
    signal.signal(signal.SIGTERM, lambda *_: stop_event.set())
    signal.signal(signal.SIGINT, lambda *_: stop_event.set())
    serve_minimal_nfs(
        export_dir=Path(args.export_dir),
        meta_out=Path(args.meta_out),
        ready_file=Path(args.ready_file) if args.ready_file else None,
        stop_event=stop_event,
        host=args.host,
        nfs_port=args.port,
    )


if __name__ == "__main__":
    main()
