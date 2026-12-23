"""worker: 클릭 Event를 Redis Queue에서 꺼내 PostgreSQL에 합산한다.

실행: python -m short.worker  (SHORT_DB_URL, SHORT_CACHE_URL이 필요하다)
"""
import os
import signal
from collections import Counter

from .storage import CLICK_QUEUE, PostgresStore

BATCH = 100
running = True


def stop(signum, frame) -> None:
    global running
    running = False


def main() -> None:
    import redis

    # PID 1로 실행되므로 SIGTERM 처리기를 직접 둬야 docker stop에 바로 끝난다.
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    db = PostgresStore(os.environ["SHORT_DB_URL"])
    r = redis.Redis.from_url(os.environ["SHORT_CACHE_URL"], decode_responses=True)
    print("worker: waiting for click events", flush=True)
    while running:
        item = r.brpop([CLICK_QUEUE], timeout=1)
        if item is None:
            continue
        codes = [item[1]] + (r.rpop(CLICK_QUEUE, BATCH - 1) or [])
        counts = Counter(codes)
        db.add_clicks(dict(counts))
        print("worker: added clicks " + " ".join(f"{c}+{n}" for c, n in sorted(counts.items())), flush=True)
    print("worker: stopped", flush=True)


if __name__ == "__main__":
    main()
