"""Application, optional backends, and request instrumentation."""

from contextlib import asynccontextmanager
from datetime import datetime, timezone
from hashlib import sha256
from html import escape
import json
import logging
import os
import secrets
import socket
import sys
import threading
import time
from uuid import UUID, uuid4, uuid5

from fastapi import Cookie, FastAPI, Header, HTTPException, Query
from fastapi.responses import HTMLResponse, JSONResponse, Response
from prometheus_client import CollectorRegistry, Counter, Histogram, generate_latest
from prometheus_client.exposition import CONTENT_TYPE_LATEST
import psycopg
from psycopg.rows import dict_row
from pydantic import BaseModel, Field
import redis
from redis.sentinel import Sentinel
from starlette.concurrency import run_in_threadpool


class JsonFormatter(logging.Formatter):
    def format(self, record):
        entry = {
            "timestamp": datetime.now(timezone.utc).isoformat(),
            "level": record.levelname.lower(),
            "service": "urdnot-api",
            "event": record.getMessage(),
        }
        entry.update(getattr(record, "fields", {}))
        # Backend exception messages can contain credentials; log only their type.
        if record.exc_info:
            entry["error_type"] = record.exc_info[0].__name__
        return json.dumps(entry)


def configure_logging():
    handler = logging.StreamHandler(sys.stdout)
    handler.setFormatter(JsonFormatter())
    logging.basicConfig(
        level=os.getenv("LOG_LEVEL", "info").upper(), handlers=[handler], force=True
    )
    # Request access records remain enabled even at a higher diagnostic LOG_LEVEL.
    logging.getLogger("urdnot-api.access").setLevel(logging.INFO)
    for name in ("uvicorn", "uvicorn.error"):
        logger = logging.getLogger(name)
        logger.handlers.clear()
        logger.propagate = True


log = logging.getLogger("urdnot-api")
access_log = logging.getLogger("urdnot-api.access")


def parse_sentinels(value):
    """Turn "host:26379,host:26379" into the list of pairs redis-py expects."""
    pairs = []
    for item in value.split(","):
        host, separator, port = item.strip().rpartition(":")
        if not separator or not host or not port.isdigit():
            raise ValueError("REDIS_SENTINELS must be a comma-separated list of host:port")
        pairs.append((host, int(port)))
    return pairs


class RequestMetrics:
    """ASGI middleware measures the full response and logs once, including errors."""

    def __init__(self, app, counter, latency):
        self.app, self.counter, self.latency = app, counter, latency

    async def __call__(self, scope, receive, send):
        if scope["type"] != "http":
            return await self.app(scope, receive, send)
        started = time.perf_counter()
        status = 500

        async def measured_send(message):
            nonlocal status
            if message["type"] == "http.response.start":
                status = message["status"]
            await send(message)

        try:
            await self.app(scope, receive, measured_send)
        finally:
            duration = time.perf_counter() - started
            route = scope.get("route")
            # Avoid unbounded metric labels from arbitrary 404 URLs.
            path = route.path if route else "unmatched"
            self.counter.labels(path=path, status=str(status)).inc()
            self.latency.labels(path=path).observe(duration)
            access_log.info("request", extra={"fields": {
                "method": scope["method"], "path": scope["path"],
                "status": status, "duration_ms": round(duration * 1000, 3),
            }})


class HollowInput(BaseModel):
    name: str
    text: str


class SessionInput(BaseModel):
    name: str = Field(min_length=1, max_length=64)


SESSION_COOKIE = "urdnot_session"
# Turns an Idempotency-Key into a record id. Changing it would make old keys
# create new records.
IDEMPOTENCY_NAMESPACE = UUID("7b0c2f4e-9a51-4d38-8c6e-2f1d5a9b4e73")


def clan_secret():
    """Return the expected X-Clan-Secret, read fresh on every call.

    CLAN_SECRET_FILE, when set, wins over CLAN_SECRET. A file can change while
    the process runs (a Kubernetes Secret mounted as a volume does), an
    environment variable can't. A missing, unreadable or empty file returns
    None so the caller fails closed instead of accepting an empty secret.
    """
    path = os.getenv("CLAN_SECRET_FILE")
    if not path:
        return os.getenv("CLAN_SECRET", "shiagur")
    try:
        with open(path, encoding="utf-8") as handle:
            value = handle.read().strip()
    except OSError:
        return None
    return value or None


def create_app():
    database_url = os.getenv("DATABASE_URL") or None
    redis_url = os.getenv("REDIS_URL") or None
    # With Sentinels, the current primary is looked up on every new connection,
    # so after a failover the app follows it without a restart. REDIS_URL then
    # only turns Redis on; its host is not used.
    sentinel_list = os.getenv("REDIS_SENTINELS")
    sentinels = parse_sentinels(sentinel_list) if sentinel_list else None
    if sentinels and not redis_url:
        raise ValueError("REDIS_SENTINELS needs REDIS_URL to be set as well")
    storage_mode = "postgres" if database_url else "in-memory"
    counter_mode = "redis" if redis_url else "in-process"
    # Where sessions live decides whether replicas are interchangeable. In
    # Redis, any replica can serve any request (stateless). In this process's
    # memory, only the replica that created a session knows it.
    session_mode = "redis" if redis_url else "in-process"
    session_ttl = int(os.getenv("SESSION_TTL_SECONDS") or 3600)
    if session_ttl < 1:
        raise ValueError("SESSION_TTL_SECONDS must be a positive number of seconds")
    sessions = {}
    hostname = socket.gethostname()
    records = {}
    headbutts = 0
    lock = threading.Lock()
    schema_lock = threading.Lock()
    schema_ready = False
    redis_client = None
    started = time.monotonic()
    registry = CollectorRegistry()
    requests = Counter(
        "http_requests_total", "Completed HTTP requests", ["path", "status"],
        registry=registry,
    )
    latency = Histogram(
        "http_request_duration_seconds", "Full HTTP request duration", ["path"],
        registry=registry,
    )

    def connect():
        return psycopg.connect(
            database_url, connect_timeout=2, row_factory=dict_row,
            options="-c statement_timeout=2000 -c lock_timeout=2000",
        )

    def ensure_schema():
        nonlocal schema_ready
        with schema_lock:
            if not schema_ready:
                with connect() as conn:
                    conn.execute("""
                        CREATE TABLE IF NOT EXISTS hollows (
                            id UUID PRIMARY KEY,
                            name TEXT NOT NULL,
                            text TEXT NOT NULL,
                            created_at TIMESTAMPTZ NOT NULL
                        )
                    """)
                schema_ready = True

    def get_redis():
        nonlocal redis_client
        with lock:
            if redis_client is None:
                options = {
                    "socket_connect_timeout": 2, "socket_timeout": 2,
                    "retry": redis.retry.Retry(redis.backoff.NoBackoff(), 0),
                }
                if sentinels:
                    # Ask the next Sentinel at once if one is dead. By default
                    # redis-py retries the same one with growing pauses, which
                    # held new Pods' first requests for up to 18 seconds.
                    redis_client = Sentinel(sentinels, sentinel_kwargs={
                        "socket_connect_timeout": 0.5, "socket_timeout": 0.5,
                        "retry": redis.retry.Retry(redis.backoff.NoBackoff(), 0),
                    }).master_for(
                        os.getenv("REDIS_SENTINEL_MASTER") or "urdnot", **options
                    )
                else:
                    redis_client = redis.Redis.from_url(redis_url, **options)
            return redis_client

    @asynccontextmanager
    async def lifespan(application):
        nonlocal started
        started = time.monotonic()
        log.info("startup", extra={"fields": {
            "storage_mode": storage_mode, "counter_mode": counter_mode,
            "session_mode": session_mode,
        }})
        if database_url:
            try:
                await run_in_threadpool(ensure_schema)
            except (psycopg.Error, ValueError):
                log.warning("dependency_unavailable", extra={"fields": {
                    "dependency": "postgres",
                }})
        try:
            yield
        finally:
            if redis_client is not None:
                await run_in_threadpool(redis_client.close)
            log.info("shutdown")

    application = FastAPI(title="urdnot-api", lifespan=lifespan)
    application.add_middleware(RequestMetrics, counter=requests, latency=latency)

    @application.get("/healthz")
    async def healthz():
        return {"status": "ok"}

    @application.get("/readyz")
    def readyz():
        failures = []
        if database_url:
            try:
                # Retry table creation if Postgres was unavailable at startup.
                ensure_schema()
                with connect() as conn:
                    conn.execute("SELECT 1")
            except (psycopg.Error, ValueError):
                failures.append("postgres")
        if redis_url:
            try:
                get_redis().ping()
            except (redis.RedisError, ValueError):
                failures.append("redis")
        if failures:
            return JSONResponse(
                status_code=503,
                content={"status": "not_ready", "failing_dependencies": failures},
            )
        return {"status": "ready"}

    @application.get("/metrics")
    def metrics():
        return Response(generate_latest(registry), headers={
            "Content-Type": CONTENT_TYPE_LATEST,
        })

    @application.get("/", response_class=HTMLResponse)
    async def index():
        clan = escape(os.getenv("CLAN_NAME", "Urdnot"))
        host = escape(hostname)
        version = escape(os.getenv("APP_VERSION", "0.1.0"))
        revision = escape(os.getenv("APP_REVISION", "unknown"))
        uptime = time.monotonic() - started
        return f"""<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>urdnot-api</title>
<meta name="viewport" content="width=device-width, initial-scale=1"></head>
<body style="font-family:system-ui;max-width:48rem;margin:3rem auto;padding:1rem">
<h1>{clan}</h1><p>Serving from hostname</p>
<strong style="font-size:clamp(2rem,6vw,4rem);overflow-wrap:anywhere">{host}</strong>
<p>Service: urdnot-api · Version: {version} · Revision: {revision}</p>
<p>Uptime: {uptime:.1f} seconds</p>
<p>Storage: {storage_mode} · Counter: {counter_mode} · Sessions: {session_mode}</p>
</body></html>"""

    @application.get("/api/hollows")
    def list_hollows():
        if database_url:
            try:
                ensure_schema()
                with connect() as conn:
                    return conn.execute(
                        "SELECT id, name, text, created_at FROM hollows "
                        "ORDER BY created_at, id"
                    ).fetchall()
            except (psycopg.Error, ValueError):
                raise HTTPException(503, detail={"dependency": "postgres"}) from None
        with lock:
            return list(records.values())

    @application.post("/api/hollows", status_code=201)
    def create_hollow(
        item: HollowInput,
        response: Response,
        x_clan_secret: str | None = Header(None),
        idempotency_key: str | None = Header(None, min_length=1, max_length=255),
    ):
        expected = clan_secret()
        if expected is None:
            raise HTTPException(503, detail={"dependency": "clan-secret"})
        if x_clan_secret is None or not secrets.compare_digest(
            x_clan_secret.encode(), expected.encode()
        ):
            raise HTTPException(403, detail="Invalid clan secret")
        # The same key always gives the same id, so the primary key stops a
        # retry from adding a second record.
        record_id = (uuid4() if idempotency_key is None
                     else uuid5(IDEMPOTENCY_NAMESPACE, idempotency_key))
        record = {
            "id": str(record_id), "name": item.name, "text": item.text,
            "created_at": datetime.now(timezone.utc).isoformat(),
        }
        stored = record
        if database_url:
            insert = (
                "INSERT INTO hollows (id, name, text, created_at) "
                "VALUES (%(id)s, %(name)s, %(text)s, %(created_at)s)"
            )
            try:
                ensure_schema()
                with connect() as conn:
                    if idempotency_key is None:
                        conn.execute(insert, record)
                    else:
                        # DO UPDATE, not DO NOTHING: the no-op update makes a
                        # repeat a write too, so its commit also waits for the
                        # second copy (synchronous replication) before we
                        # confirm it. It also returns the existing row.
                        stored = conn.execute(
                            insert + " ON CONFLICT (id) DO UPDATE SET id = EXCLUDED.id "
                            "RETURNING id, name, text, created_at", record,
                        ).fetchone()
            except (psycopg.Error, ValueError):
                raise HTTPException(503, detail={"dependency": "postgres"}) from None
        else:
            with lock:
                stored = records.setdefault(record["id"], record)
        if idempotency_key is None:
            return record
        if (stored["name"], stored["text"]) != (item.name, item.text):
            raise HTTPException(
                422, detail="Idempotency-Key was already used for a different record"
            )
        # Postgres returns UUID and datetime objects, in the server's time zone.
        if isinstance(stored["created_at"], datetime):
            stored = {
                **stored, "id": str(stored["id"]),
                "created_at": stored["created_at"].astimezone(timezone.utc).isoformat(),
            }
        if stored["created_at"] != record["created_at"]:
            response.headers["Idempotent-Replayed"] = "true"
        return stored

    @application.get("/api/headbutts")
    def count_headbutts():
        nonlocal headbutts
        if redis_url:
            try:
                return {"count": get_redis().incr("urdnot-api:headbutts")}
            except (redis.RedisError, ValueError):
                raise HTTPException(503, detail={"dependency": "redis"}) from None
        with lock:
            headbutts += 1
            return {"count": headbutts}

    def session_key(token):
        # Redis stores a hash of the token, so reading Redis (a dump, MONITOR)
        # doesn't reveal a value that could be replayed as a cookie.
        return "urdnot-api:session:" + sha256(token.encode()).hexdigest()

    def session_view(name, visits):
        # served_by shows which replica answered: with sessions in Redis it
        # changes between requests while name and visits carry on.
        return {"name": name, "visits": visits, "served_by": hostname,
                "store": session_mode}

    @application.post("/api/session", status_code=201)
    def create_session(item: SessionInput, response: Response):
        token = secrets.token_urlsafe(32)
        if redis_url:
            try:
                pipe = get_redis().pipeline()
                pipe.hset(session_key(token), mapping={"name": item.name, "visits": 0})
                pipe.expire(session_key(token), session_ttl)
                pipe.execute()
            except (redis.RedisError, ValueError):
                raise HTTPException(503, detail={"dependency": "redis"}) from None
        else:
            with lock:
                sessions[token] = {
                    "name": item.name, "visits": 0,
                    "expires": time.monotonic() + session_ttl,
                }
        # HttpOnly: page scripts can't read it. Add Secure once the service is
        # only reached over HTTPS; the labs use plain HTTP.
        response.set_cookie(SESSION_COOKIE, token, max_age=session_ttl,
                            httponly=True, samesite="lax", path="/api")
        return session_view(item.name, 0)

    @application.get("/api/session")
    def read_session(urdnot_session: str | None = Cookie(None)):
        if not urdnot_session:
            raise HTTPException(401, detail="No session")
        if redis_url:
            key = session_key(urdnot_session)
            try:
                # One MULTI/EXEC round trip. Each request counts a visit and
                # pushes the expiry out again (a sliding timeout).
                pipe = get_redis().pipeline()
                pipe.hget(key, "name")
                pipe.hincrby(key, "visits", 1)
                pipe.expire(key, session_ttl)
                name, visits, _ = pipe.execute()
                if name is None:
                    # HINCRBY created a key for an unknown or expired session.
                    get_redis().delete(key)
            except (redis.RedisError, ValueError):
                raise HTTPException(503, detail={"dependency": "redis"}) from None
            if name is None:
                raise HTTPException(401, detail="Unknown or expired session")
            return session_view(name.decode(), visits)
        with lock:
            session = sessions.get(urdnot_session)
            if session and session["expires"] < time.monotonic():
                del sessions[urdnot_session]
                session = None
            if session is None:
                raise HTTPException(401, detail="Unknown or expired session")
            session["visits"] += 1
            session["expires"] = time.monotonic() + session_ttl
            return session_view(session["name"], session["visits"])

    @application.delete("/api/session", status_code=204)
    def delete_session(response: Response, urdnot_session: str | None = Cookie(None)):
        if urdnot_session:
            if redis_url:
                try:
                    get_redis().delete(session_key(urdnot_session))
                except (redis.RedisError, ValueError):
                    raise HTTPException(503, detail={"dependency": "redis"}) from None
            else:
                with lock:
                    sessions.pop(urdnot_session, None)
        response.delete_cookie(SESSION_COOKIE, path="/api")

    @application.get("/api/charge")
    def charge(ms: int = Query(200, ge=1, le=10000)):
        wall_start = time.perf_counter()
        cpu_start = time.thread_time()
        value = 1
        # A sync handler runs in the thread pool, keeping the event loop responsive.
        # Thread CPU time ensures concurrent requests each consume their own budget.
        while (time.thread_time() - cpu_start) * 1000 < ms:
            value = (value * 1664525 + 1013904223) & 0xFFFFFFFF
        return {
            "requested_ms": ms,
            "duration_ms": round((time.perf_counter() - wall_start) * 1000, 3),
            "cpu_ms": round((time.thread_time() - cpu_start) * 1000, 3),
        }

    return application


app = create_app()
