#!/usr/bin/env python3
"""Weighted feature-parity probes for Bloodpool.

The probes exercise a built bloodpool binary against the PostgreSQL container
started by autoresearch.sh. Each probe is independent: a missing feature fails
that probe but the suite still exits 0 so the weighted feature_score can move.
Infrastructure failures (Docker/PostgreSQL unavailable) exit 1.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import hmac
import json
import os
import re
import select
import shutil
import signal
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
from contextlib import contextmanager
from dataclasses import dataclass, field
from pathlib import Path


# Weights follow the modern-pooler weighting in agent://MarketFeatureMatrix:
# transaction pooling, prepared statements in transaction mode, SCRAM/auth_query,
# TLS, admin/reload/metrics, and multi-host failover carry the most weight.
CHECKS: list[tuple[str, int]] = [
    # Existing session-mode baseline (keep these green).
    ("session_basic", 5),
    ("session_reset", 6),
    ("upstream_scram", 5),
    ("cancel_route", 6),
    ("graceful_shutdown", 6),
    ("copy_protocol", 5),
    ("extended_protocol", 5),
    ("wait_timeout", 4),
    ("server_health_recovery", 4),
    # Modern parity features.
    ("txn_config", 8),
    ("txn_release", 34),
    ("txn_error_cleanup", 14),
    ("txn_disconnect_cleanup", 10),
    ("txn_extended", 10),
    ("statement_config", 4),
    ("prepared_txn", 30),
    ("auth_scram_client", 28),
    ("auth_md5_client", 18),
    ("auth_trust_client", 8),
    ("auth_query", 24),
    ("client_tls_require", 26),
    ("upstream_tls_verify", 22),
    ("client_idle_timeout", 10),
    ("idle_transaction_timeout", 14),
    ("admin_show", 14),
    ("admin_pause_resume", 12),
    ("sighup_reload", 22),
    ("metrics_http", 16),
    ("multi_upstream_failover", 20),
    ("startup_params", 16),
    ("database_mapping", 18),
]
WEIGHTS = dict(CHECKS)


class PGError(Exception):
    def __init__(self, fields: dict[str, str]):
        self.fields = fields
        self.sqlstate = fields.get("C", "")
        self.message = fields.get("M", "PostgreSQL error")
        super().__init__(f"{self.sqlstate}: {self.message}")


class PGConnectionClosed(Exception):
    pass


def recv_exact(sock: socket.socket, n: int) -> bytes:
    out = bytearray()
    while len(out) < n:
        chunk = sock.recv(n - len(out))
        if not chunk:
            raise PGConnectionClosed("connection closed while reading")
        out.extend(chunk)
    return bytes(out)


def send_message(sock: socket.socket, tag: bytes, payload: bytes = b"") -> None:
    sock.sendall(tag + struct.pack("!I", len(payload) + 4) + payload)


def cstring(value: str | bytes) -> bytes:
    if isinstance(value, str):
        value = value.encode()
    return value + b"\0"


def parse_error_fields(payload: bytes) -> dict[str, str]:
    fields: dict[str, str] = {}
    pos = 0
    while pos < len(payload) and payload[pos] != 0:
        code = chr(payload[pos])
        pos += 1
        end = payload.find(b"\0", pos)
        if end < 0:
            break
        fields[code] = payload[pos:end].decode("utf-8", "replace")
        pos = end + 1
    return fields


def parse_row_description(payload: bytes) -> list[str]:
    if len(payload) < 2:
        return []
    count = struct.unpack("!H", payload[:2])[0]
    pos = 2
    fields: list[str] = []
    for _ in range(count):
        end = payload.find(b"\0", pos)
        if end < 0:
            break
        fields.append(payload[pos:end].decode("utf-8", "replace"))
        pos = end + 1 + 18  # table oid, attr num, type oid, type size, typmod, format
    return fields


def parse_data_row(payload: bytes) -> list[str | None]:
    if len(payload) < 2:
        return []
    count = struct.unpack("!H", payload[:2])[0]
    pos = 2
    row: list[str | None] = []
    for _ in range(count):
        if pos + 4 > len(payload):
            break
        size = struct.unpack("!i", payload[pos : pos + 4])[0]
        pos += 4
        if size < 0:
            row.append(None)
        else:
            row.append(payload[pos : pos + size].decode("utf-8", "replace"))
            pos += size
    return row


@dataclass
class QueryResult:
    fields: list[str] = field(default_factory=list)
    rows: list[list[str | None]] = field(default_factory=list)
    command: str = ""
    error: PGError | None = None
    copy_out: bytes = b""
    txn_status: str = "I"

    def scalar(self, default: str | None = None) -> str | None:
        if self.rows and self.rows[0]:
            return self.rows[0][0]
        return default


class PGConn:
    def __init__(
        self,
        host: str,
        port: int,
        user: str,
        database: str,
        password: str = "",
        *,
        sslmode: str = "disable",
        ssl_ca: str | None = None,
        ssl_hostname: str = "localhost",
        params: dict[str, str] | None = None,
        timeout: float = 5.0,
    ):
        self.host = host
        self.port = port
        self.user = user
        self.database = database
        self.password = password
        self.timeout = timeout
        self.txn_status = "I"
        self.pid: int | None = None
        self.secret: int | None = None
        self.server_params: dict[str, str] = {}
        self.sock = socket.create_connection((host, port), timeout=timeout)
        self.sock.settimeout(timeout)
        try:
            if sslmode != "disable":
                self.sock.sendall(struct.pack("!II", 8, 80877103))
                response = recv_exact(self.sock, 1)
                if response == b"S":
                    if ssl_ca:
                        ctx = ssl.create_default_context(cafile=ssl_ca)
                        ctx.check_hostname = True
                    else:
                        ctx = ssl._create_unverified_context()
                    self.sock = ctx.wrap_socket(self.sock, server_hostname=ssl_hostname)
                elif response == b"N":
                    if sslmode in ("require", "verify-ca", "verify-full"):
                        raise PGConnectionClosed("server refused SSL")
                else:
                    raise PGConnectionClosed(f"invalid SSLRequest response {response!r}")
            self.sock.sendall(self._startup_packet(user, database, params or {}))
            self._read_until_ready()
        except Exception:
            self.close()
            raise

    @staticmethod
    def _startup_packet(user: str, database: str, params: dict[str, str]) -> bytes:
        pairs = [("user", user), ("database", database), *params.items()]
        body = struct.pack("!I", 196608)
        for key, value in pairs:
            body += cstring(key) + cstring(value)
        body += b"\0"
        return struct.pack("!I", len(body) + 4) + body

    def _read_until_ready(self) -> QueryResult:
        result = QueryResult()
        while True:
            tag_b, payload = self._read_message()
            tag = tag_b.decode("latin1")
            if tag == "R":
                self._auth_response(payload)
            elif tag == "S":
                self._parameter_status(payload)
            elif tag == "K":
                if len(payload) >= 8:
                    self.pid, self.secret = struct.unpack("!II", payload[:8])
            elif tag == "E":
                result.error = PGError(parse_error_fields(payload))
            elif tag == "Z":
                if payload:
                    self.txn_status = payload[:1].decode("latin1")
                result.txn_status = self.txn_status
                break
            elif tag == "T":
                result.fields = parse_row_description(payload)
            elif tag == "D":
                result.rows.append(parse_data_row(payload))
            elif tag == "C":
                result.command = payload.rstrip(b"\0").decode("utf-8", "replace")
            elif tag == "H":
                result.copy_out = b""
            elif tag == "d":
                result.copy_out += payload
            elif tag in ("N", "A", "1", "2", "3", "t", "n", "s"):
                pass
        return result

    def _read_message(self) -> tuple[bytes, bytes]:
        tag_b = recv_exact(self.sock, 1)
        length = struct.unpack("!I", recv_exact(self.sock, 4))[0]
        if length < 4:
            raise PGConnectionClosed("invalid backend message length")
        payload = recv_exact(self.sock, length - 4)
        return tag_b, payload

    def _parameter_status(self, payload: bytes) -> None:
        parts = payload.split(b"\0")
        if len(parts) >= 2:
            self.server_params[parts[0].decode("utf-8", "replace")] = parts[1].decode(
                "utf-8", "replace"
            )

    def _auth_response(self, payload: bytes) -> None:
        if len(payload) < 4:
            raise PGConnectionClosed("short authentication message")
        code = struct.unpack("!I", payload[:4])[0]
        if code == 0:
            return
        if code == 3:  # cleartext
            send_message(self.sock, b"p", cstring(self.password))
            return
        if code == 5:  # md5
            if len(payload) < 8:
                raise PGConnectionClosed("short MD5 salt")
            salt = payload[4:8]
            inner = hashlib.md5((self.password + self.user).encode()).hexdigest().encode()
            outer = hashlib.md5(inner + salt).hexdigest()
            send_message(self.sock, b"p", b"md5" + outer.encode() + b"\0")
            return
        if code == 10:  # SASL
            mechanisms = [m for m in payload[4:].split(b"\0") if m]
            if b"SCRAM-SHA-256" not in mechanisms:
                raise PGError({"C": "28000", "M": "server does not offer SCRAM-SHA-256"})
            nonce = base64.b64encode(os.urandom(18)).decode().rstrip("=")
            self._scram_nonce = nonce
            self._scram_first_bare = f"n=,r={nonce}"
            client_first = f"n,,{self._scram_first_bare}".encode()
            body = b"SCRAM-SHA-256\0" + struct.pack("!I", len(client_first)) + client_first
            send_message(self.sock, b"p", body)
            return
        if code == 11:  # SASL continue
            server_first = payload[4:].decode("utf-8", "replace")
            attrs = _parse_scram_attrs(server_first)
            nonce = attrs.get("r", "")
            if not nonce.startswith(self._scram_nonce):
                raise PGError({"C": "08P01", "M": "invalid SCRAM server nonce"})
            salt = base64.b64decode(attrs["s"])
            iterations = int(attrs["i"])
            salted = hashlib.pbkdf2_hmac(
                "sha256", self.password.encode(), salt, iterations
            )
            client_key = hmac.new(salted, b"Client Key", hashlib.sha256).digest()
            stored_key = hashlib.sha256(client_key).digest()
            self._scram_server_key = hmac.new(
                salted, b"Server Key", hashlib.sha256
            ).digest()
            final_without_proof = f"c=biws,r={nonce}"
            auth_message = ",".join(
                [self._scram_first_bare, server_first, final_without_proof]
            )
            client_sig = hmac.new(
                stored_key, auth_message.encode(), hashlib.sha256
            ).digest()
            proof = bytes(a ^ b for a, b in zip(client_key, client_sig))
            client_final = final_without_proof + ",p=" + base64.b64encode(proof).decode()
            self._scram_auth_message = auth_message
            send_message(self.sock, b"p", client_final.encode())
            return
        if code == 12:  # SASL final
            server_final = payload[4:].decode("utf-8", "replace")
            attrs = _parse_scram_attrs(server_final)
            if "v" in attrs:
                expected = hmac.new(
                    self._scram_server_key,
                    self._scram_auth_message.encode(),
                    hashlib.sha256,
                ).digest()
                actual = base64.b64decode(attrs["v"])
                if not hmac.compare_digest(expected, actual):
                    raise PGError({"C": "08P01", "M": "invalid SCRAM server signature"})
            return
        raise PGError({"C": "28000", "M": f"unsupported authentication request {code}"})

    def send_query(self, sql: str) -> None:
        send_message(self.sock, b"Q", cstring(sql))

    def query(self, sql: str) -> QueryResult:
        self.send_query(sql)
        return self._read_until_ready()

    def query_ok(self, sql: str) -> QueryResult:
        result = self.query(sql)
        if result.error:
            raise result.error
        return result

    def parse_sync(self, statement: str, sql: str) -> QueryResult:
        parse = cstring(statement) + cstring(sql) + struct.pack("!H", 0)
        send_message(self.sock, b"P", parse)
        send_message(self.sock, b"S")
        return self._read_until_ready()

    def bind_execute(self, statement: str, params: list[str] | None = None) -> QueryResult:
        params = params or []
        bind = cstring("") + cstring(statement) + struct.pack("!H", 0)
        bind += struct.pack("!H", len(params))
        for value in params:
            raw = value.encode()
            bind += struct.pack("!i", len(raw)) + raw
        bind += struct.pack("!H", 0)
        send_message(self.sock, b"B", bind)
        send_message(self.sock, b"D", b"P" + cstring(""))
        send_message(self.sock, b"E", cstring("") + struct.pack("!I", 0))
        send_message(self.sock, b"S")
        return self._read_until_ready()

    def extended(self, sql: str, params: list[str] | None = None, statement: str = "") -> QueryResult:
        params = params or []
        # Send Parse/Bind/Describe/Execute/Sync in one batch. Splitting Parse
        # and Bind with a Sync between them drops the unnamed statement on
        # PostgreSQL once the implicit transaction ends.
        parse = cstring(statement) + cstring(sql) + struct.pack("!H", 0)
        bind = cstring("") + cstring(statement) + struct.pack("!H", 0)
        bind += struct.pack("!H", len(params))
        for value in params:
            raw = value.encode()
            bind += struct.pack("!i", len(raw)) + raw
        bind += struct.pack("!H", 0)
        send_message(self.sock, b"P", parse)
        send_message(self.sock, b"B", bind)
        send_message(self.sock, b"D", b"P" + cstring(""))
        send_message(self.sock, b"E", cstring("") + struct.pack("!I", 0))
        send_message(self.sock, b"S")
        return self._read_until_ready()

    def send_cancel(self) -> None:
        if self.pid is None or self.secret is None:
            raise AssertionError("connection has no BackendKeyData")
        body = struct.pack("!IIII", 16, 80877102, self.pid, self.secret)
        sock = socket.create_connection((self.host, self.port), timeout=self.timeout)
        try:
            sock.sendall(body)
        finally:
            sock.close()

    def wait_closed(self, timeout: float = 2.0) -> bool:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            remaining = max(0.01, deadline - time.monotonic())
            readable, _, _ = select.select([self.sock], [], [], remaining)
            if not readable:
                continue
            try:
                data = self.sock.recv(1)
            except (ConnectionError, OSError):
                return True
            if not data:
                return True
        return False

    def close(self) -> None:
        try:
            if getattr(self, "sock", None) is not None:
                try:
                    self.sock.sendall(b"X" + struct.pack("!I", 4))
                except OSError:
                    pass
                self.sock.close()
        finally:
            self.sock = None


def _parse_scram_attrs(text: str) -> dict[str, str]:
    attrs: dict[str, str] = {}
    for part in text.split(","):
        if len(part) >= 2 and part[1] == "=":
            attrs[part[0]] = part[2:]
    return attrs


def free_port() -> int:
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def wait_port(port: int, proc: subprocess.Popen, timeout: float = 5.0) -> None:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            raise RuntimeError(f"process exited with status {proc.returncode} before listening")
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                return
        except OSError:
            time.sleep(0.05)
    raise RuntimeError(f"timed out waiting for port {port}")


@dataclass
class Pooler:
    proc: subprocess.Popen
    port: int
    config_path: Path
    log_path: Path
    config: dict

    def rewrite_config(self, overrides: dict | None = None, users: list[dict] | None = None) -> None:
        cfg = dict(self.config)
        if overrides:
            cfg.update(overrides)
        if users is not None:
            cfg["users"] = users
        _write_config(self.config_path, cfg)

    def stop(self) -> tuple[int, str]:
        if self.proc.poll() is None:
            self.proc.send_signal(signal.SIGTERM)
            try:
                self.proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=2)
        try:
            log = self.log_path.read_text(errors="replace")
        except OSError:
            log = ""
        return self.proc.returncode or 0, log


def _render_toml_value(value: object) -> str:
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, str):
        return json.dumps(value)
    if isinstance(value, list):
        return "[" + ", ".join(json.dumps(v) for v in value) + "]"
    return str(value)


def _write_config(path: Path, cfg: dict) -> None:
    lines: list[str] = []
    for key, value in cfg.items():
        if key in ("users", "databases") or value is None:
            continue
        lines.append(f"{key} = {_render_toml_value(value)}")
    lines.append("")
    for user in cfg.get("users", []):
        lines.append("[[users]]")
        lines.append(f"name = {json.dumps(user['name'])}")
        lines.append(f"password = {json.dumps(user['password'])}")
        lines.append("")
    for database in cfg.get("databases", []):
        lines.append("[[databases]]")
        for key, value in database.items():
            if value is None:
                continue
            lines.append(f"{key} = {_render_toml_value(value)}")
        lines.append("")
    path.write_text("\n".join(lines))


class Context:
    def __init__(self, args: argparse.Namespace):
        self.binary = Path(args.binary).resolve()
        self.pg_container = args.pg_container
        self.pg_port = int(args.pg_port)
        self.pg_password = args.pg_password
        self.ca_cert = str(Path(args.ca_cert).resolve())
        self.server_cert = str(Path(args.server_cert).resolve())
        self.server_key = str(Path(args.server_key).resolve())
        self.work = Path(args.work_dir)
        self.work.mkdir(parents=True, exist_ok=True)

    def psql(self, sql: str, database: str = "postgres") -> str:
        cmd = [
            "docker",
            "exec",
            "--env",
            f"PGPASSWORD={self.pg_password}",
            self.pg_container,
            "psql",
            "--host",
            "127.0.0.1",
            "--port",
            "5432",
            "--username",
            "postgres",
            "--dbname",
            database,
            "--no-psqlrc",
            "--tuples-only",
            "--no-align",
            "--set",
            "ON_ERROR_STOP=1",
            "--command",
            sql,
        ]
        result = subprocess.run(cmd, capture_output=True, text=True)
        if result.returncode != 0:
            raise RuntimeError(
                f"psql failed ({result.returncode}): {result.stderr.strip()}"
            )
        return result.stdout.strip()

    def base_config(self, port: int, overrides: dict | None = None) -> dict:
        cfg = {
            "listen_host": "127.0.0.1",
            "listen_port": port,
            "upstream_host": "127.0.0.1",
            "upstream_port": self.pg_port,
            "pool_mode": "session",
            "pool_size": 10,
            "max_client_conn": 100,
            "max_server_conns": 50,
            "wait_timeout_ms": 3000,
            "idle_timeout_ms": 300000,
            "connect_timeout_ms": 3000,
            "shutdown_timeout_ms": 1000,
            "log_level": "debug",
            "users": [{"name": "postgres", "password": "bloodpool_test"}],
        }
        if overrides:
            cfg.update(overrides)
        return cfg

    @contextmanager
    def pooler(self, name: str, overrides: dict | None = None, users: list[dict] | None = None):
        port = free_port()
        cfg = self.base_config(port, overrides)
        if users is not None:
            cfg["users"] = users
        cfg_dir = self.work / "configs"
        cfg_dir.mkdir(parents=True, exist_ok=True)
        cfg_path = cfg_dir / f"{name}.toml"
        _write_config(cfg_path, cfg)
        log_path = self.work / "logs" / f"{name}.log"
        log_path.parent.mkdir(parents=True, exist_ok=True)
        with open(log_path, "wb") as log_file:
            proc = subprocess.Popen(
                [str(self.binary), "--config", str(cfg_path)],
                stdout=log_file,
                stderr=subprocess.STDOUT,
            )
        handle = Pooler(proc=proc, port=port, config_path=cfg_path, log_path=log_path, config=cfg)
        try:
            wait_port(port, proc)
            yield handle
        except Exception as exc:
            # Include the tail of the pooler log in the probe failure message.
            raise AssertionError(f"{exc} (pooler log: {tail_log(log_path)})") from exc
        finally:
            handle.stop()


def tail_log(path: Path, lines: int = 8) -> str:
    try:
        text = path.read_text(errors="replace")
    except OSError:
        return ""
    tail = "\n".join(text.splitlines()[-lines:])
    return tail[-800:]


def expect(condition: bool, message: str) -> None:
    if not condition:
        raise AssertionError(message)


def check_query(port: int, sql: str, **kwargs) -> QueryResult:
    defaults = dict(
        host="127.0.0.1",
        port=port,
        user="postgres",
        database="postgres",
        password="bloodpool_test",
    )
    defaults.update(kwargs)
    conn = PGConn(**defaults)
    try:
        return conn.query_ok(sql)
    finally:
        conn.close()


# ---------------------------------------------------------------------------
# Probes
# ---------------------------------------------------------------------------


def probe_session_basic(ctx: Context) -> None:
    with ctx.pooler("session_basic") as p:
        result = check_query(p.port, "SELECT 1")
        expect(result.scalar() == "1", f"expected 1, got {result.scalar()!r}")


def probe_session_reset(ctx: Context) -> None:
    with ctx.pooler("session_reset", {"pool_size": 1, "max_server_conns": 1}) as p:
        conn = PGConn("127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test")
        try:
            conn.query_ok("CREATE TEMP TABLE parity_tmp(x int)")
            conn.query_ok("INSERT INTO parity_tmp VALUES (1)")
        finally:
            # Close without explicit DISCARD: the pooler must reset before reuse.
            conn.close()
        time.sleep(0.15)
        result = check_query(p.port, "SELECT to_regclass('parity_tmp') IS NULL")
        expect(result.scalar() == "t", f"temp state leaked across sessions: {result.rows}")


def probe_upstream_scram(ctx: Context) -> None:
    with ctx.pooler("upstream_scram") as p:
        result = check_query(p.port, "SELECT current_user")
        expect(result.scalar() == "postgres", f"unexpected current_user {result.scalar()!r}")


def probe_cancel_route(ctx: Context) -> None:
    with ctx.pooler("cancel_route", {"pool_size": 1, "max_server_conns": 1}) as p:
        conn = PGConn("127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test")
        try:
            conn.send_query("SELECT pg_sleep(5)")
            time.sleep(0.25)
            started = time.monotonic()
            conn.send_cancel()
            result = conn._read_until_ready()
            elapsed = time.monotonic() - started
            expect(result.error is not None, "cancelled query did not return an error")
            expect(
                result.error.sqlstate == "57014",
                f"expected SQLSTATE 57014, got {result.error.sqlstate}",
            )
            expect(elapsed < 3.0, f"cancel took {elapsed:.2f}s")
        finally:
            conn.close()


def probe_graceful_shutdown(ctx: Context) -> None:
    with ctx.pooler("graceful", {"shutdown_timeout_ms": 4000}) as p:
        conn = PGConn("127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test")
        state: dict[str, object] = {}

        def run_active() -> None:
            try:
                state["result"] = conn.query("SELECT 7 FROM pg_sleep(1.2)")
            except Exception as exc:  # noqa: BLE001
                state["error"] = exc

        thread = threading.Thread(target=run_active)
        thread.start()
        time.sleep(0.25)
        p.proc.send_signal(signal.SIGTERM)
        # New connections must be refused while draining.
        refused = False
        try:
            c2 = PGConn("127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test", timeout=1.0)
            c2.close()
        except Exception:  # noqa: BLE001
            refused = True
        thread.join(timeout=4)
        conn.close()
        expect(refused, "listener accepted a new connection during graceful shutdown")
        expect("error" not in state, f"active query failed: {state.get('error')}")
        result = state.get("result")
        expect(isinstance(result, QueryResult) and result.error is None, "active query did not complete")
        expect(result.scalar() == "7", f"unexpected active query result {result.rows}")
        status = p.proc.wait(timeout=4)
        expect(status == 0, f"pooler exited with status {status}")


def probe_copy_protocol(ctx: Context) -> None:
    with ctx.pooler("copy") as p:
        result = check_query(
            p.port, "COPY (SELECT 11 UNION ALL SELECT 22 ORDER BY 1) TO STDOUT"
        )
        text = result.copy_out.decode("utf-8", "replace")
        expect("11" in text and "22" in text, f"COPY output not received: {text!r}")


def probe_extended_protocol(ctx: Context) -> None:
    with ctx.pooler("extended") as p:
        conn = PGConn("127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test")
        try:
            result = conn.extended("SELECT $1::int + 1", ["41"])
            expect(result.error is None, f"extended query error: {result.error}")
            expect(result.scalar() == "42", f"expected 42, got {result.scalar()!r}")
        finally:
            conn.close()


def probe_wait_timeout(ctx: Context) -> None:
    with ctx.pooler(
        "wait_timeout", {"pool_size": 1, "max_server_conns": 1, "wait_timeout_ms": 300}
    ) as p:
        holder = PGConn("127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test")
        try:
            holder.query_ok("SELECT 1")
            started = time.monotonic()
            timed_out = False
            waiter = None
            try:
                # The pooler may keep a waiting client in authentication until a
                # backend is available, so either connection setup or the first
                # query can observe the timeout.
                waiter = PGConn(
                    "127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test", timeout=3.0
                )
                result = waiter.query("SELECT 1")
                if result.error is not None:
                    timed_out = True
                else:
                    raise AssertionError(
                        f"waiting query unexpectedly succeeded: {result.rows}"
                    )
            except (PGError, PGConnectionClosed, OSError):
                timed_out = True
            finally:
                if waiter is not None:
                    waiter.close()
            elapsed = time.monotonic() - started
            expect(timed_out, "waiting client did not observe a timeout")
            expect(0.15 <= elapsed < 2.5, f"wait timeout elapsed {elapsed:.2f}s")
        finally:
            holder.close()


def probe_server_health_recovery(ctx: Context) -> None:
    with ctx.pooler("health", {"pool_size": 1, "max_server_conns": 1}) as p:
        conn = PGConn("127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test")
        try:
            conn.query_ok("SELECT 1")
        finally:
            conn.close()
        ctx.psql(
            "SELECT pg_terminate_backend(pid) FROM pg_stat_activity "
            "WHERE application_name = 'bloodpool'"
        )
        time.sleep(0.15)
        result = check_query(p.port, "SELECT 1")
        expect(result.scalar() == "1", "pooler did not recover a terminated backend")


def probe_txn_config(ctx: Context) -> None:
    with ctx.pooler("txn_config", {"pool_mode": "transaction"}) as p:
        result = check_query(p.port, "SELECT 1")
        expect(result.scalar() == "1", "transaction mode config did not serve a query")


def probe_txn_release(ctx: Context) -> None:
    with ctx.pooler(
        "txn_release", {"pool_mode": "transaction", "pool_size": 1, "max_server_conns": 1}
    ) as p:
        a = PGConn("127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test")
        b = PGConn("127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test")
        try:
            a.query_ok("BEGIN")
            expect(a.txn_status == "T", f"expected txn status T, got {a.txn_status}")
            a.query_ok("SELECT 1")
            b_result: dict[str, object] = {}

            def run_b() -> None:
                try:
                    b_result["result"] = b.query("SELECT 2")
                except Exception as exc:  # noqa: BLE001
                    b_result["error"] = exc

            thread = threading.Thread(target=run_b)
            thread.start()
            time.sleep(0.35)
            expect(thread.is_alive(), "second client was not blocked while first held transaction")
            a.query_ok("COMMIT")
            thread.join(timeout=2.5)
            expect(not thread.is_alive(), "second client remained blocked after COMMIT")
            expect("error" not in b_result, f"second client failed: {b_result.get('error')}")
            result = b_result.get("result")
            expect(isinstance(result, QueryResult), "second client returned no result")
            expect(result.error is None, f"second client error: {result.error}")
            expect(result.scalar() == "2", f"expected 2, got {result.scalar()!r}")
            # The first client remains connected and must be able to run another transaction.
            after = a.query_ok("SELECT 3")
            expect(after.scalar() == "3", "first client could not reacquire a backend")
        finally:
            a.close()
            b.close()


def probe_txn_error_cleanup(ctx: Context) -> None:
    with ctx.pooler(
        "txn_error", {"pool_mode": "transaction", "pool_size": 1, "max_server_conns": 1}
    ) as p:
        a = PGConn("127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test")
        try:
            a.query_ok("BEGIN")
            failed = a.query("SELECT 1/0")
            expect(failed.error is not None, "expected division-by-zero error")
            expect(a.txn_status == "E", f"expected failed txn status E, got {a.txn_status}")
            a.query_ok("ROLLBACK")
            expect(a.txn_status == "I", f"expected idle txn status I, got {a.txn_status}")
        finally:
            a.close()
        time.sleep(0.1)
        result = check_query(p.port, "SELECT 1")
        expect(result.scalar() == "1", "backend was not reusable after failed transaction")
        # Session state changed inside a transaction must not leak into the next checkout.
        c = PGConn("127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test")
        try:
            c.query_ok("BEGIN")
            c.query_ok("SET statement_timeout = '12345ms'")
            c.query_ok("COMMIT")
        finally:
            c.close()
        time.sleep(0.1)
        leaked = check_query(p.port, "SHOW statement_timeout")
        expect(
            leaked.scalar() in ("0", "0ms", None),
            f"statement_timeout leaked across transaction: {leaked.rows}",
        )


def probe_txn_disconnect_cleanup(ctx: Context) -> None:
    with ctx.pooler(
        "txn_disconnect",
        {"pool_mode": "transaction", "pool_size": 1, "max_server_conns": 1},
    ) as p:
        a = PGConn("127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test")
        try:
            a.query_ok("BEGIN")
            a.query_ok("SELECT 1")
            # Abrupt close without ROLLBACK/Terminate.
            raw = a.sock
            a.sock = None
            raw.close()
        finally:
            if a.sock is not None:
                a.close()
        time.sleep(0.2)
        result = check_query(p.port, "SELECT 1")
        expect(result.scalar() == "1", "backend was not recovered after client disconnect")


def probe_txn_extended(ctx: Context) -> None:
    with ctx.pooler(
        "txn_extended",
        {"pool_mode": "transaction", "pool_size": 1, "max_server_conns": 1},
    ) as p:
        conn = PGConn("127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test")
        try:
            result = conn.extended("SELECT $1::int * 2", ["21"])
            expect(result.error is None, f"extended txn query failed: {result.error}")
            expect(result.scalar() == "42", f"expected 42, got {result.scalar()!r}")
        finally:
            conn.close()
        time.sleep(0.1)
        result = check_query(p.port, "SELECT 5")
        expect(result.scalar() == "5", "simple query after extended transaction failed")


def probe_statement_config(ctx: Context) -> None:
    with ctx.pooler("statement_config", {"pool_mode": "statement"}) as p:
        result = check_query(p.port, "SELECT 1")
        expect(result.scalar() == "1", "statement mode config did not serve a query")


def probe_prepared_txn(ctx: Context) -> None:
    with ctx.pooler(
        "prepared_txn",
        {
            "pool_mode": "transaction",
            "pool_size": 1,
            "max_server_conns": 1,
            "max_prepared_statements": 16,
        },
    ) as p:
        a = PGConn("127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test")
        try:
            parsed = a.parse_sync("parity_stmt", "SELECT $1::int + 1")
            expect(parsed.error is None, f"Parse failed: {parsed.error}")
            first = a.bind_execute("parity_stmt", ["41"])
            expect(first.error is None, f"first prepared execute failed: {first.error}")
            expect(first.scalar() == "42", f"expected 42, got {first.scalar()!r}")
        finally:
            a.close()
        # Another client forces the server connection through the pool.
        other = check_query(p.port, "SELECT 9")
        expect(other.scalar() == "9", "other client failed")
        time.sleep(0.1)
        # A second client prepares the same statement name with different SQL; the
        # pooler must keep per-client prepared names distinct and re-prepare as needed.
        b = PGConn("127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test")
        try:
            parsed = b.parse_sync("parity_stmt", "SELECT $1::int + 100")
            expect(parsed.error is None, f"second client Parse failed: {parsed.error}")
            result = b.bind_execute("parity_stmt", ["1"])
            expect(result.error is None, f"second client execute failed: {result.error}")
            expect(result.scalar() == "101", f"expected 101, got {result.scalar()!r}")
        finally:
            b.close()


def probe_auth_scram_client(ctx: Context) -> None:
    with ctx.pooler("auth_scram", {"auth_type": "scram-sha-256"}) as p:
        conn = PGConn("127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test")
        try:
            result = conn.query_ok("SELECT 1")
            expect(result.scalar() == "1", "SCRAM-authenticated query failed")
        finally:
            conn.close()
        failed = False
        try:
            bad = PGConn("127.0.0.1", p.port, "postgres", "postgres", "wrong-password")
            bad.close()
        except (PGError, PGConnectionClosed):
            failed = True
        expect(failed, "wrong password was accepted under SCRAM auth")


def probe_auth_md5_client(ctx: Context) -> None:
    with ctx.pooler("auth_md5", {"auth_type": "md5"}) as p:
        conn = PGConn("127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test")
        try:
            result = conn.query_ok("SELECT 1")
            expect(result.scalar() == "1", "MD5-authenticated query failed")
        finally:
            conn.close()
        failed = False
        try:
            bad = PGConn("127.0.0.1", p.port, "postgres", "postgres", "wrong-password")
            bad.close()
        except (PGError, PGConnectionClosed):
            failed = True
        expect(failed, "wrong password was accepted under MD5 auth")


def probe_auth_trust_client(ctx: Context) -> None:
    with ctx.pooler("auth_trust", {"auth_type": "trust"}) as p:
        conn = PGConn("127.0.0.1", p.port, "postgres", "postgres", "")
        try:
            result = conn.query_ok("SELECT 1")
            expect(result.scalar() == "1", "trust-authenticated query failed")
        finally:
            conn.close()


def probe_auth_query(ctx: Context) -> None:
    # Set up a plaintext credential source and a matching upstream role.
    ctx.psql(
        "DO $$ BEGIN "
        "IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'parity_query') THEN "
        "CREATE ROLE parity_query LOGIN PASSWORD 'querypass'; "
        "END IF; "
        "EXCEPTION WHEN duplicate_object THEN NULL; END $$;"
    )
    ctx.psql(
        "CREATE TABLE IF NOT EXISTS bloodpool_auth_users("
        "username text PRIMARY KEY, password text NOT NULL)"
    )
    ctx.psql(
        "INSERT INTO bloodpool_auth_users(username, password) "
        "VALUES ('parity_query', 'querypass') "
        "ON CONFLICT (username) DO UPDATE SET password = EXCLUDED.password"
    )
    with ctx.pooler(
        "auth_query",
        {
            "auth_type": "scram-sha-256",
            "auth_query": "SELECT username, password FROM bloodpool_auth_users WHERE username = $1",
            "auth_user": "postgres",
            "auth_password": "bloodpool_test",
        },
    ) as p:
        conn = PGConn("127.0.0.1", p.port, "parity_query", "postgres", "querypass")
        try:
            result = conn.query_ok("SELECT current_user")
            expect(result.scalar() == "parity_query", f"unexpected user {result.scalar()!r}")
        finally:
            conn.close()
        failed = False
        try:
            bad = PGConn("127.0.0.1", p.port, "parity_query", "postgres", "wrongpass")
            bad.close()
        except (PGError, PGConnectionClosed):
            failed = True
        expect(failed, "wrong password was accepted via auth_query")


def probe_client_tls_require(ctx: Context) -> None:
    overrides = {
        "client_tls_mode": "require",
        "client_tls_cert_file": ctx.server_cert,
        "client_tls_key_file": ctx.server_key,
    }
    with ctx.pooler("client_tls", overrides) as p:
        conn = PGConn(
            "127.0.0.1",
            p.port,
            "postgres",
            "postgres",
            "bloodpool_test",
            sslmode="require",
            ssl_ca=ctx.ca_cert,
            ssl_hostname="localhost",
        )
        try:
            result = conn.query_ok("SELECT 1")
            expect(result.scalar() == "1", "TLS client query failed")
        finally:
            conn.close()
        rejected = False
        try:
            plain = PGConn(
                "127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test", timeout=1.5
            )
            plain.close()
        except (PGError, PGConnectionClosed, OSError):
            rejected = True
        expect(rejected, "plaintext client was accepted while client_tls_mode=require")


def probe_upstream_tls_verify(ctx: Context) -> None:
    overrides = {
        "upstream_tls_mode": "verify-full",
        "upstream_tls_ca_file": ctx.ca_cert,
        "upstream_tls_server_name": "localhost",
        "pool_size": 1,
        "max_server_conns": 1,
    }
    with ctx.pooler("upstream_tls", overrides) as p:
        conn = PGConn("127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test")
        try:
            result = conn.query_ok("SELECT 1")
            expect(result.scalar() == "1", "upstream TLS query failed")
            tls = ctx.psql(
                "SELECT coalesce(bool_or(s.ssl), false) FROM pg_stat_activity a "
                "JOIN pg_stat_ssl s ON s.pid = a.pid "
                "WHERE a.application_name = 'bloodpool'"
            )
            expect(tls == "t", f"upstream backend did not use TLS: {tls!r}")
        finally:
            conn.close()


def probe_client_idle_timeout(ctx: Context) -> None:
    with ctx.pooler(
        "client_idle",
        {"client_idle_timeout_ms": 300, "pool_size": 1, "max_server_conns": 1},
    ) as p:
        conn = PGConn("127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test")
        try:
            conn.query_ok("SELECT 1")
            closed = conn.wait_closed(timeout=2.0)
            expect(closed, "idle client was not closed by client_idle_timeout_ms")
        finally:
            conn.close()


def probe_idle_transaction_timeout(ctx: Context) -> None:
    with ctx.pooler(
        "idle_txn",
        {
            "pool_mode": "transaction",
            "idle_transaction_timeout_ms": 300,
            "pool_size": 1,
            "max_server_conns": 1,
        },
    ) as p:
        a = PGConn("127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test")
        try:
            a.query_ok("BEGIN")
            time.sleep(0.8)
            # The pooler must terminate the idle transaction/connection.
            failed_or_closed = False
            try:
                result = a.query("SELECT 1")
                failed_or_closed = result.error is not None
            except (PGError, PGConnectionClosed, OSError):
                failed_or_closed = True
            expect(failed_or_closed, "idle transaction was not terminated")
        finally:
            try:
                a.close()
            except Exception:  # noqa: BLE001
                pass
        time.sleep(0.1)
        result = check_query(p.port, "SELECT 1")
        expect(result.scalar() == "1", "backend not usable after idle transaction timeout")


def probe_admin_show(ctx: Context) -> None:
    overrides = {"admin_db": "bloodpool_admin", "admin_users": ["postgres"]}
    with ctx.pooler("admin_show", overrides) as p:
        normal = PGConn("127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test")
        admin = PGConn(
            "127.0.0.1", p.port, "postgres", "bloodpool_admin", "bloodpool_test"
        )
        try:
            normal.query_ok("SELECT 1")
            result = admin.query("SHOW POOLS")
            expect(result.error is None, f"SHOW POOLS failed: {result.error}")
            fields = {f.lower() for f in result.fields}
            required = {"user", "database", "active", "idle", "waiting"}
            expect(
                required.issubset(fields),
                f"SHOW POOLS fields {sorted(fields)} missing {sorted(required - fields)}",
            )
            expect(len(result.rows) >= 1, "SHOW POOLS returned no rows")
            row_text = " ".join(str(v) for r in result.rows for v in r)
            expect("postgres" in row_text, "SHOW POOLS did not include active pool row")
        finally:
            normal.close()
            admin.close()


def probe_admin_pause_resume(ctx: Context) -> None:
    overrides = {"admin_db": "bloodpool_admin", "admin_users": ["postgres"]}
    with ctx.pooler("admin_pause", overrides) as p:
        admin = PGConn(
            "127.0.0.1", p.port, "postgres", "bloodpool_admin", "bloodpool_test"
        )
        try:
            result = admin.query("PAUSE")
            expect(result.error is None, f"PAUSE failed: {result.error}")
            client = PGConn("127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test")
            state: dict[str, object] = {}

            def run_query() -> None:
                try:
                    state["result"] = client.query("SELECT 1")
                except Exception as exc:  # noqa: BLE001
                    state["error"] = exc

            thread = threading.Thread(target=run_query)
            thread.start()
            time.sleep(0.4)
            expect(thread.is_alive(), "query was not paused by PAUSE")
            resumed = admin.query("RESUME")
            expect(resumed.error is None, f"RESUME failed: {resumed.error}")
            thread.join(timeout=2.5)
            expect(not thread.is_alive(), "query did not resume after RESUME")
            expect("error" not in state, f"paused query failed: {state.get('error')}")
            result = state.get("result")
            expect(isinstance(result, QueryResult) and result.error is None, "no result after RESUME")
            expect(result.scalar() == "1", "wrong result after RESUME")
            client.close()
        finally:
            admin.close()


def probe_sighup_reload(ctx: Context) -> None:
    # Use a dedicated upstream role so the pooler can authenticate to PostgreSQL
    # with the same password it uses to authenticate the client.
    ctx.psql(
        "DO $$ BEGIN "
        "IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'parity_reload') THEN "
        "CREATE ROLE parity_reload LOGIN; "
        "END IF; "
        "END $$;"
    )
    ctx.psql("ALTER ROLE parity_reload PASSWORD 'reloadpass1'")
    users1 = [{"name": "parity_reload", "password": "reloadpass1"}]
    users2 = [{"name": "parity_reload", "password": "reloadpass2"}]
    with ctx.pooler("sighup", users=users1) as p:
        conn = PGConn("127.0.0.1", p.port, "parity_reload", "postgres", "reloadpass1")
        conn.close()
        ctx.psql("ALTER ROLE parity_reload PASSWORD 'reloadpass2'")
        p.rewrite_config(users=users2)
        p.proc.send_signal(signal.SIGHUP)
        time.sleep(0.4)
        old_ok = True
        try:
            old = PGConn(
                "127.0.0.1", p.port, "parity_reload", "postgres", "reloadpass1", timeout=1.5
            )
            old.close()
        except (PGError, PGConnectionClosed, OSError):
            old_ok = False
        expect(not old_ok, "old password still accepted after SIGHUP reload")
        new = PGConn("127.0.0.1", p.port, "parity_reload", "postgres", "reloadpass2")
        try:
            result = new.query_ok("SELECT 1")
            expect(result.scalar() == "1", "new password query failed after reload")
        finally:
            new.close()


def probe_metrics_http(ctx: Context) -> None:
    metrics_port = free_port()
    overrides = {"metrics_host": "127.0.0.1", "metrics_port": metrics_port}
    with ctx.pooler("metrics", overrides) as p:
        client = PGConn("127.0.0.1", p.port, "postgres", "postgres", "bloodpool_test")
        try:
            client.query_ok("SELECT 1")
            with urllib.request.urlopen(
                f"http://127.0.0.1:{metrics_port}/metrics", timeout=2
            ) as response:
                body = response.read().decode("utf-8", "replace")
                status = response.status
            expect(status == 200, f"metrics status {status}")
            match = re.search(r"^bloodpool_clients_active\s+([0-9.]+)$", body, re.M)
            expect(match is not None, "missing bloodpool_clients_active metric")
            expect(float(match.group(1)) >= 1.0, "clients_active was not >= 1")
            match_b = re.search(r"^bloodpool_backends_active\s+([0-9.]+)$", body, re.M)
            expect(match_b is not None, "missing bloodpool_backends_active metric")
            expect(float(match_b.group(1)) >= 1.0, "backends_active was not >= 1")
        finally:
            client.close()


def probe_multi_upstream_failover(ctx: Context) -> None:
    dead_port = free_port()
    overrides = {
        "upstream_hosts": [
            f"127.0.0.1:{dead_port}",
            f"127.0.0.1:{ctx.pg_port}",
        ],
        "connect_timeout_ms": 1000,
    }
    with ctx.pooler("multi_upstream", overrides) as p:
        result = check_query(p.port, "SELECT 1")
        expect(result.scalar() == "1", "failover to second upstream failed")


def probe_database_mapping(ctx: Context) -> None:
    ctx.psql(
        "DO $$ BEGIN "
        "IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'parity_map_user') THEN "
        "CREATE ROLE parity_map_user LOGIN; "
        "END IF; "
        "END $$;"
    )
    ctx.psql("ALTER ROLE parity_map_user WITH LOGIN PASSWORD 'mappass1'")
    if ctx.psql("SELECT 1 FROM pg_database WHERE datname = 'parity_map_db'") != "1":
        ctx.psql("CREATE DATABASE parity_map_db")
    databases = [
        {
            "name": "app_alias",
            "upstream_database": "parity_map_db",
            "user": "parity_map_user",
            "password": "mappass1",
        },
        {
            "name": "pass_alias",
            "upstream_database": "parity_map_db",
        },
        {
            "name": "*",
            "upstream_database": "postgres",
        },
    ]
    with ctx.pooler("database_mapping", {"databases": databases}) as p:
        conn = PGConn("127.0.0.1", p.port, "postgres", "app_alias", "bloodpool_test")
        try:
            result = conn.query_ok("SELECT current_database(), current_user")
            expect(
                result.rows == [["parity_map_db", "parity_map_user"]],
                f"fixed-credential mapping returned {result.rows!r}",
            )
            conn.send_query("SELECT pg_sleep(5)")
            time.sleep(0.25)
            started = time.monotonic()
            conn.send_cancel()
            cancelled = conn._read_until_ready()
            elapsed = time.monotonic() - started
            expect(
                cancelled.error is not None and cancelled.error.sqlstate == "57014",
                f"mapped cancel did not return 57014: {cancelled.error}",
            )
            expect(elapsed < 3.0, f"mapped cancel took {elapsed:.2f}s")
        finally:
            conn.close()
        bad = True
        try:
            wrong = PGConn("127.0.0.1", p.port, "postgres", "app_alias", "wrong-password")
            wrong.close()
        except (PGError, PGConnectionClosed):
            bad = False
        expect(not bad, "database mapping bypassed client password authentication")
        passthrough = PGConn("127.0.0.1", p.port, "postgres", "pass_alias", "bloodpool_test")
        try:
            result = passthrough.query_ok("SELECT current_database(), current_user")
            expect(
                result.rows == [["parity_map_db", "postgres"]],
                f"passthrough mapping returned {result.rows!r}",
            )
        finally:
            passthrough.close()
        wildcard = PGConn("127.0.0.1", p.port, "postgres", "unmapped_database", "bloodpool_test")
        try:
            result = wildcard.query_ok("SELECT current_database(), current_user")
            expect(
                result.rows == [["postgres", "postgres"]],
                f"wildcard mapping returned {result.rows!r}",
            )
        finally:
            wildcard.close()


def probe_startup_params(ctx: Context) -> None:
    overrides = {"ignore_startup_parameters": ["options"]}
    with ctx.pooler("startup_params", overrides) as p:
        conn = PGConn(
            "127.0.0.1",
            p.port,
            "postgres",
            "postgres",
            "bloodpool_test",
            params={
                "application_name": "parity_probe",
                "client_encoding": "UTF8",
                "options": "-c statement_timeout=0",
            },
        )
        try:
            app = conn.query_ok("SHOW application_name").scalar()
            expect(
                app is not None and "parity_probe" in app,
                f"application_name was not forwarded: {app!r}",
            )
            enc = conn.query_ok("SHOW client_encoding").scalar()
            expect(
                enc is not None and enc.upper() == "UTF8",
                f"client_encoding was not forwarded: {enc!r}",
            )
        finally:
            conn.close()


PROBES = {
    "session_basic": probe_session_basic,
    "session_reset": probe_session_reset,
    "upstream_scram": probe_upstream_scram,
    "cancel_route": probe_cancel_route,
    "graceful_shutdown": probe_graceful_shutdown,
    "copy_protocol": probe_copy_protocol,
    "extended_protocol": probe_extended_protocol,
    "wait_timeout": probe_wait_timeout,
    "server_health_recovery": probe_server_health_recovery,
    "txn_config": probe_txn_config,
    "txn_release": probe_txn_release,
    "txn_error_cleanup": probe_txn_error_cleanup,
    "txn_disconnect_cleanup": probe_txn_disconnect_cleanup,
    "txn_extended": probe_txn_extended,
    "statement_config": probe_statement_config,
    "prepared_txn": probe_prepared_txn,
    "auth_scram_client": probe_auth_scram_client,
    "auth_md5_client": probe_auth_md5_client,
    "auth_trust_client": probe_auth_trust_client,
    "auth_query": probe_auth_query,
    "client_tls_require": probe_client_tls_require,
    "upstream_tls_verify": probe_upstream_tls_verify,
    "client_idle_timeout": probe_client_idle_timeout,
    "idle_transaction_timeout": probe_idle_transaction_timeout,
    "admin_show": probe_admin_show,
    "admin_pause_resume": probe_admin_pause_resume,
    "sighup_reload": probe_sighup_reload,
    "metrics_http": probe_metrics_http,
    "multi_upstream_failover": probe_multi_upstream_failover,
    "startup_params": probe_startup_params,
    "database_mapping": probe_database_mapping,
}


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", required=True)
    parser.add_argument("--pg-container", required=True)
    parser.add_argument("--pg-port", required=True, type=int)
    parser.add_argument("--pg-password", default="bloodpool_test")
    parser.add_argument("--ca-cert", required=True)
    parser.add_argument("--server-cert", required=True)
    parser.add_argument("--server-key", required=True)
    parser.add_argument("--work-dir", required=True)
    parser.add_argument("--only", default="")
    args = parser.parse_args()

    if not os.path.exists(args.binary):
        print(f"missing binary {args.binary}", file=sys.stderr)
        return 1
    ctx = Context(args)
    only = [name.strip() for name in args.only.split(",") if name.strip()]
    selected = only or [name for name, _ in CHECKS]
    unknown = [name for name in selected if name not in PROBES or name not in WEIGHTS]
    if unknown:
        print(f"unknown probes: {unknown}", file=sys.stderr)
        return 1

    passed_weight = 0
    total_weight = sum(WEIGHTS[name] for name in selected)
    passed = 0
    for name in selected:
        weight = WEIGHTS[name]
        started = time.monotonic()
        try:
            PROBES[name](ctx)
        except Exception as exc:  # noqa: BLE001
            detail = str(exc).replace("\n", " ")[:400]
            print(f"CHECK {name} FAIL weight={weight} elapsed={time.monotonic()-started:.2f}s :: {detail}")
        else:
            passed += 1
            passed_weight += weight
            print(f"CHECK {name} PASS weight={weight} elapsed={time.monotonic()-started:.2f}s")

    score = 100.0 * passed_weight / total_weight if total_weight else 0.0
    print(f"METRIC feature_score={score:.4f}")
    print(f"METRIC feature_passed={passed}")
    print(f"METRIC feature_total={len(selected)}")
    print(f"METRIC feature_weight_passed={passed_weight}")
    print(f"METRIC feature_weight_total={total_weight}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
