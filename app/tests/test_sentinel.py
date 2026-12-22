"""Week 12: with REDIS_SENTINELS the app follows the Redis primary after a failover."""

import time

import pytest
import redis
from fastapi.testclient import TestClient
from redis.sentinel import Sentinel

from app.main import create_app, parse_sentinels


def test_parse_sentinels():
    assert parse_sentinels("a:26379, b:26380") == [("a", 26379), ("b", 26380)]


@pytest.mark.parametrize("value", ["a", "a:", ":26379", "a:port", "a:1,"])
def test_malformed_list_stops_startup(monkeypatch, value):
    monkeypatch.setenv("REDIS_URL", "redis://unused")
    monkeypatch.setenv("REDIS_SENTINELS", value)
    with pytest.raises(ValueError):
        create_app()


def test_sentinels_without_redis_url_stop_startup(monkeypatch):
    monkeypatch.delenv("REDIS_URL", raising=False)
    monkeypatch.setenv("REDIS_SENTINELS", "a:26379")
    with pytest.raises(ValueError):
        create_app()


def test_new_primary_is_used_after_failover(monkeypatch):
    monkeypatch.setenv("REDIS_URL", "redis://unused")
    monkeypatch.setenv("REDIS_SENTINELS", "a:26379,b:26379")
    primary = ["old", 6379]
    dialled = []

    def discover(self, name):
        assert name == "urdnot"
        return tuple(primary)

    def refuse(self, host, *args, **kwargs):
        dialled.append(host)
        raise redis.ConnectionError("refused")

    monkeypatch.setattr(Sentinel, "discover_master", discover)
    monkeypatch.setattr(redis.sentinel.SentinelManagedConnection, "connect_to",
                        lambda self, address: refuse(self, address[0]))
    with TestClient(create_app()) as client:
        assert client.get("/api/headbutts").status_code == 503
        primary[0] = "new"
        assert client.get("/api/headbutts").status_code == 503
    assert dialled[0] == "old" and dialled[-1] == "new"


def test_dead_sentinels_are_skipped_quickly(monkeypatch):
    # Port 1 refuses connections. With redis-py's default retries this takes many seconds.
    monkeypatch.setenv("REDIS_URL", "redis://unused")
    monkeypatch.setenv("REDIS_SENTINELS", "127.0.0.1:1,127.0.0.1:1")
    with TestClient(create_app()) as client:
        started = time.monotonic()
        assert client.get("/api/headbutts").status_code == 503
        assert time.monotonic() - started < 1
