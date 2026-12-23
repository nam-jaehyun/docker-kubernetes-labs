"""link-controller: ShortLink(short.example.com/v1alpha1) 객체와 api의 링크를 맞춘다.

구조: list·watch로 받은 객체를 Cache에 두고(informer), 바뀐 객체의 이름을 작업 Queue에 넣는다.
작업자는 Queue에서 이름을 하나씩 꺼내 reconcile()을 부른다. 실패하면 대기를 늘려 다시 넣고,
성공해도 RESYNC_SECONDS 뒤에 다시 넣어 클릭 수를 갱신한다.
"""
import json
import logging
import os
import signal
import sys
import threading
import time
import urllib.error
import urllib.request

from kubernetes import client, config, watch
from kubernetes.client.rest import ApiException

GROUP, VERSION, PLURAL = "short.example.com", "v1alpha1", "shortlinks"
NS = os.environ.get("WATCH_NAMESPACE", "short")
API = os.environ.get("SHORT_API", "http://api:8000")
FINALIZER = "short.example.com/cleanup"
RESYNC = int(os.environ.get("RESYNC_SECONDS", "30"))

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(message)s", datefmt="%H:%M:%S")
log = logging.getLogger("link-controller")


class WorkQueue:
    """같은 이름은 Queue에 한 번만 들어간다. add_after는 정한 시각에 넣는다."""

    def __init__(self):
        self._cv = threading.Condition()
        self._items, self._due = [], {}

    def add(self, key):
        with self._cv:
            if key not in self._items:
                self._items.append(key)
                self._cv.notify()

    def add_after(self, key, seconds):
        with self._cv:
            at = time.monotonic() + seconds
            self._due[key] = min(at, self._due.get(key, at))
            self._cv.notify()

    def get(self):
        with self._cv:
            while True:
                now = time.monotonic()
                for key, at in list(self._due.items()):
                    if at <= now:
                        del self._due[key]
                        if key not in self._items:
                            self._items.append(key)
                if self._items:
                    return self._items.pop(0)
                wait = min(self._due.values(), default=now + 60) - now
                self._cv.wait(timeout=max(wait, 0.1))


cache = {}          # 이름 → 마지막으로 받은 객체
queue = WorkQueue()


def informer(crd):
    """처음에 목록 전체를 받고(list), 그 뒤로는 변경만 받는다(watch)."""
    while True:
        try:
            objs = crd.list_namespaced_custom_object(GROUP, VERSION, NS, PLURAL)
            cache.clear()
            for o in objs["items"]:
                cache[o["metadata"]["name"]] = o
                queue.add(o["metadata"]["name"])
            log.info("list: %d shortlinks", len(objs["items"]))
            rv = objs["metadata"]["resourceVersion"]
            for ev in watch.Watch().stream(crd.list_namespaced_custom_object, GROUP, VERSION, NS, PLURAL,
                                           resource_version=rv, timeout_seconds=300):
                o, name = ev["object"], ev["object"]["metadata"]["name"]
                if ev["type"] == "DELETED":
                    cache.pop(name, None)
                else:
                    cache[name] = o
                queue.add(name)
        except ApiException as e:          # 410 Gone: resourceVersion이 오래됐다. 다시 list부터
            if e.status != 410:
                log.warning("watch: %s", e.reason)
                time.sleep(5)
        except Exception as e:
            log.warning("watch: %s", e)
            time.sleep(5)


def call(method, path, body=None):
    """api에 HTTP 요청을 보내 (상태 코드, JSON 본문)을 돌려준다."""
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(API + path, data=data, method=method,
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            raw = r.read()
            return r.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as e:
        return e.code, None


def reconcile(crd, name):
    obj = cache.get(name)
    if obj is None:                         # 이미 지워진 객체
        return
    meta, spec = obj["metadata"], obj["spec"]
    code, target = spec["code"], spec["target"]
    finalizers = meta.get("finalizers", [])

    if meta.get("deletionTimestamp"):       # 삭제 요청: 뒷정리 후 이름표를 뺀다
        if FINALIZER in finalizers:
            status, _ = call("DELETE", f"/links/{code}")
            if status not in (204, 404):    # 404는 이미 없는 것이므로 성공으로 본다
                raise RuntimeError(f"DELETE /links/{code} -> {status}")
            log.info("%s: DELETE /links/%s -> %d, remove finalizer", name, code, status)
            crd.patch_namespaced_custom_object(GROUP, VERSION, NS, PLURAL, name, {"metadata": {
                "finalizers": [f for f in finalizers if f != FINALIZER],
                "resourceVersion": meta["resourceVersion"]}})
        return

    if FINALIZER not in finalizers:         # 먼저 이름표를 붙인다. 바뀐 객체는 watch로 다시 온다
        crd.patch_namespaced_custom_object(GROUP, VERSION, NS, PLURAL, name, {"metadata": {
            "finalizers": finalizers + [FINALIZER], "resourceVersion": meta["resourceVersion"]}})
        log.info("%s: add finalizer", name)
        return

    status, link = call("GET", f"/links/{code}")        # 실제 상태
    if status == 404:                                   # 없으면 만든다
        status, _ = call("POST", "/links", {"code": code, "url": target})
        if status not in (201, 409):                    # 409: 그사이 누가 만들었다. 다시 읽는다
            raise RuntimeError(f"POST /links -> {status}")
        log.info("%s: POST /links %s -> %d", name, code, status)
        status, link = call("GET", f"/links/{code}")
    if status != 200:
        raise RuntimeError(f"GET /links/{code} -> {status}")

    if link["url"] == target:
        phase, cond = "Ready", {"type": "Ready", "status": "True", "reason": "Registered"}
    else:                                   # 다른 대상으로 이미 있는 링크는 덮어쓰지 않는다
        phase, cond = "Conflict", {"type": "Ready", "status": "False", "reason": "TargetMismatch"}
    new = {"observedGeneration": meta["generation"], "phase": phase,
           "clicks": link["clicks"], "conditions": [cond]}
    if obj.get("status") != new:            # 같으면 쓰지 않는다(쓰면 watch가 또 부른다)
        crd.patch_namespaced_custom_object_status(GROUP, VERSION, NS, PLURAL, name, {"status": new})
        log.info("%s: status %s clicks=%d (generation %d)", name, phase, link["clicks"], meta["generation"])
    queue.add_after(name, RESYNC)


def main():
    # Container의 PID 1은 기본 동작이 없는 SIGTERM을 무시하므로, 받으면 바로 끝나게 한다
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    try:
        config.load_incluster_config()
    except config.ConfigException:
        config.load_kube_config()
    crd = client.CustomObjectsApi()
    threading.Thread(target=informer, args=(crd,), daemon=True).start()
    delay = {}
    while True:
        name = queue.get()
        try:
            reconcile(crd, name)
            delay.pop(name, None)
        except Exception as e:              # 실패하면 1, 2, 4 ... 60초 뒤 다시
            delay[name] = min(delay.get(name, 0.5) * 2, 60)
            log.warning("%s: %s, retry in %ds", name, e, delay[name])
            queue.add_after(name, delay[name])


if __name__ == "__main__":
    main()
