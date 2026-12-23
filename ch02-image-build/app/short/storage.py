"""링크 저장소.

SHORT_STORE 환경 변수로 저장소를 고른다.
  memory   : Process 메모리 (기본값, 재시작하면 사라진다)
  postgres : PostgreSQL (db 구성 요소를 더할 때 구현한다)
  redis    : Redis Cache (cache 구성 요소를 더할 때 구현한다)
"""
import os
import threading
from typing import Protocol


class Store(Protocol):
    def add(self, code: str, url: str) -> bool:
        """code가 비어 있으면 저장하고 True, 이미 있으면 False."""

    def get(self, code: str) -> str | None:
        """code에 연결된 원래 주소. 없으면 None."""

    def ping(self) -> bool:
        """요청을 받을 준비가 됐는지 (readyz에서 쓴다)."""


class MemoryStore:
    def __init__(self) -> None:
        self._links: dict[str, str] = {}
        self._lock = threading.Lock()

    def add(self, code: str, url: str) -> bool:
        with self._lock:
            if code in self._links:
                return False
            self._links[code] = url
            return True

    def get(self, code: str) -> str | None:
        return self._links.get(code)

    def ping(self) -> bool:
        return True


def make_store(kind: str | None = None) -> Store:
    kind = (kind or os.environ.get("SHORT_STORE", "memory")).lower()
    if kind == "memory":
        return MemoryStore()
    if kind in ("postgres", "redis"):
        raise NotImplementedError(f"SHORT_STORE={kind} is not implemented yet")
    raise ValueError(f"unknown SHORT_STORE: {kind}")
