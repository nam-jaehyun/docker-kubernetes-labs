"""링크 저장소.

SHORT_STORE 환경 변수로 저장소를 고른다.
  memory   : Process 메모리 (기본값, 재시작하면 사라진다)
  postgres : PostgreSQL (접속 주소는 SHORT_DB_URL)

SHORT_CACHE_URL(예: redis://cache:6379/0)을 주면 조회 앞에 Redis Cache를 둔다 (cache-aside).
이때 클릭 Event는 Redis List에 쌓이고, worker가 꺼내 PostgreSQL에 합산한다.
"""
import os
import threading
from typing import Protocol

CLICK_QUEUE = "short:clicks"
CACHE_TTL = 3600  # 초

SCHEMA = """
CREATE TABLE IF NOT EXISTS links (
    code       text PRIMARY KEY,
    url        text NOT NULL,
    clicks     bigint NOT NULL DEFAULT 0,
    created_at timestamptz NOT NULL DEFAULT now()
)
"""


class Store(Protocol):
    def add(self, code: str, url: str) -> bool:
        """code가 비어 있으면 저장하고 True, 이미 있으면 False."""

    def lookup(self, code: str) -> tuple[str | None, str | None]:
        """(원래 주소 또는 None, Cache 결과 "hit"/"miss" 또는 Cache가 없으면 None)."""

    def record_click(self, code: str) -> None:
        """Redirect 한 번을 기록한다."""

    def info(self, code: str) -> dict | None:
        """code, url, clicks. 없으면 None."""

    def delete(self, code: str) -> bool:
        """code를 지우고 True, 없으면 False."""

    def ping(self) -> bool:
        """요청을 받을 준비가 됐는지 (readyz에서 쓴다)."""


class MemoryStore:
    def __init__(self) -> None:
        self._links: dict[str, str] = {}
        self._clicks: dict[str, int] = {}
        self._lock = threading.Lock()

    def add(self, code: str, url: str) -> bool:
        with self._lock:
            if code in self._links:
                return False
            self._links[code] = url
            self._clicks[code] = 0
            return True

    def lookup(self, code: str) -> tuple[str | None, str | None]:
        return self._links.get(code), None

    def record_click(self, code: str) -> None:
        with self._lock:
            self._clicks[code] = self._clicks.get(code, 0) + 1

    def info(self, code: str) -> dict | None:
        url = self._links.get(code)
        if url is None:
            return None
        return {"code": code, "url": url, "clicks": self._clicks.get(code, 0)}

    def delete(self, code: str) -> bool:
        with self._lock:
            self._clicks.pop(code, None)
            return self._links.pop(code, None) is not None

    def ping(self) -> bool:
        return True


class PostgresStore:
    def __init__(self, dsn: str) -> None:
        import psycopg
        from psycopg_pool import ConnectionPool

        # 처음 한 번은 직접 접속해 Table을 만든다. 접속할 수 없으면 여기서 바로 실패한다.
        with psycopg.connect(dsn, connect_timeout=5, autocommit=True) as conn:
            conn.execute(SCHEMA)
        self._pool = ConnectionPool(dsn, min_size=1, max_size=4, open=True,
                                    check=ConnectionPool.check_connection)

    def add(self, code: str, url: str) -> bool:
        with self._pool.connection() as conn:
            cur = conn.execute(
                "INSERT INTO links (code, url) VALUES (%s, %s) ON CONFLICT (code) DO NOTHING",
                (code, url))
            return cur.rowcount == 1

    def lookup(self, code: str) -> tuple[str | None, str | None]:
        with self._pool.connection() as conn:
            row = conn.execute("SELECT url FROM links WHERE code = %s", (code,)).fetchone()
        return (row[0] if row else None), None

    def record_click(self, code: str) -> None:
        self.add_clicks({code: 1})

    def add_clicks(self, counts: dict[str, int]) -> None:
        with self._pool.connection() as conn:
            for code, n in counts.items():
                conn.execute("UPDATE links SET clicks = clicks + %s WHERE code = %s", (n, code))

    def info(self, code: str) -> dict | None:
        with self._pool.connection() as conn:
            row = conn.execute("SELECT url, clicks FROM links WHERE code = %s", (code,)).fetchone()
        return {"code": code, "url": row[0], "clicks": row[1]} if row else None

    def delete(self, code: str) -> bool:
        with self._pool.connection() as conn:
            cur = conn.execute("DELETE FROM links WHERE code = %s", (code,))
            return cur.rowcount == 1

    def ping(self) -> bool:
        try:
            with self._pool.connection(timeout=2) as conn:
                conn.execute("SELECT 1")
            return True
        except Exception:
            return False


class CachedStore:
    """조회는 Redis를 먼저 보고, 없으면 저장소에서 읽어 Redis에 넣는다 (cache-aside)."""

    def __init__(self, inner: Store, cache_url: str) -> None:
        import redis

        self._inner = inner
        self._r = redis.Redis.from_url(cache_url, socket_timeout=2, decode_responses=True)

    def add(self, code: str, url: str) -> bool:
        return self._inner.add(code, url)

    def lookup(self, code: str) -> tuple[str | None, str | None]:
        url = self._r.get(f"link:{code}")
        if url is not None:
            return url, "hit"
        url, _ = self._inner.lookup(code)
        if url is not None:
            self._r.set(f"link:{code}", url, ex=CACHE_TTL)
        return url, "miss"

    def record_click(self, code: str) -> None:
        # Redirect 응답을 늦추지 않도록 DB에 바로 쓰지 않고 Queue에 넣는다.
        self._r.lpush(CLICK_QUEUE, code)

    def info(self, code: str) -> dict | None:
        return self._inner.info(code)

    def delete(self, code: str) -> bool:
        # 저장소에서 지운 뒤 Cache도 지워, 지운 링크가 TTL 동안 남아 있지 않게 한다.
        deleted = self._inner.delete(code)
        self._r.delete(f"link:{code}")
        return deleted

    def ping(self) -> bool:
        try:
            return bool(self._r.ping()) and self._inner.ping()
        except Exception:
            return False


def make_store(kind: str | None = None) -> Store:
    kind = (kind or os.environ.get("SHORT_STORE", "memory")).lower()
    if kind == "memory":
        store: Store = MemoryStore()
    elif kind == "postgres":
        store = PostgresStore(os.environ["SHORT_DB_URL"])
    else:
        raise ValueError(f"unknown SHORT_STORE: {kind}")
    cache_url = os.environ.get("SHORT_CACHE_URL")
    if cache_url:
        store = CachedStore(store, cache_url)
    return store
