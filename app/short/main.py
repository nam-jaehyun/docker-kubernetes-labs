"""short.example.com의 api: 단축 링크 생성, 조회(Redirect), 삭제, 상태 확인, 지표."""
import os
import secrets
import string
import time

from fastapi import FastAPI, HTTPException, Request, Response
from fastapi.responses import RedirectResponse
from prometheus_client import CONTENT_TYPE_LATEST, generate_latest
from pydantic import BaseModel, Field, HttpUrl

from . import __version__, telemetry
from .storage import make_store

BASE_URL = os.environ.get("SHORT_BASE_URL", "https://short.example.com").rstrip("/")
CODE_CHARS = string.ascii_lowercase + string.digits
CODE_LEN = 6

app = FastAPI(title="short api", version=__version__)
telemetry.setup_logging()
tracing = telemetry.setup_tracing(app, __version__)   # 저장소보다 먼저(db 호출을 계측하려면)
if tracing:
    with telemetry.quiet():
        store = make_store()
else:
    store = make_store()


@app.middleware("http")
async def observe(request: Request, call_next):
    start = time.perf_counter()
    status = 500
    try:
        response = await call_next(request)
        status = response.status_code
        return response
    finally:
        telemetry.observe(request, telemetry.route_of(app, request.scope), status, time.perf_counter() - start)


class LinkIn(BaseModel):
    url: HttpUrl
    code: str | None = Field(default=None, pattern=f"^[a-z0-9]{{{CODE_LEN}}}$")


class LinkOut(BaseModel):
    code: str
    url: str
    short_url: str


class LinkInfo(BaseModel):
    code: str
    url: str
    clicks: int


def new_code() -> str:
    return "".join(secrets.choice(CODE_CHARS) for _ in range(CODE_LEN))


@app.post("/links", status_code=201, response_model=LinkOut)
def create_link(link: LinkIn) -> LinkOut:
    url = str(link.url)
    if link.code:
        if not store.add(link.code, url):
            raise HTTPException(status_code=409, detail="code already exists")
        code = link.code
    else:
        code = new_code()
        while not store.add(code, url):
            code = new_code()
    telemetry.LINKS_CREATED.inc()
    return LinkOut(code=code, url=url, short_url=f"{BASE_URL}/{code}")


@app.get("/healthz")
def healthz() -> dict:
    return {"status": "ok"}


@app.get("/readyz")
def readyz(response: Response) -> dict:
    if tracing:
        with telemetry.quiet():
            ok = store.ping()
    else:
        ok = store.ping()
    if not ok:
        response.status_code = 503
        return {"status": "not ready"}
    return {"status": "ready"}


@app.get("/metrics")
def metrics() -> Response:
    # Prometheus Text 형식(HELP·TYPE 줄 포함). 요청 수·처리 시간, 링크·Redirect·Cache Counter, Process 지표
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


@app.get("/links/{code}", response_model=LinkInfo)
def link_info(code: str) -> LinkInfo:
    info = store.info(code)
    if info is None:
        raise HTTPException(status_code=404, detail="unknown code")
    return LinkInfo(**info)


@app.delete("/links/{code}", status_code=204)
def delete_link(code: str) -> Response:
    if not store.delete(code):
        raise HTTPException(status_code=404, detail="unknown code")
    return Response(status_code=204)


@app.get("/{code}")
def redirect(code: str) -> RedirectResponse:
    url, cache = store.lookup(code)
    if url is None:
        raise HTTPException(status_code=404, detail="unknown code")
    store.record_click(code)
    telemetry.REDIRECTS.inc()
    headers = None
    if cache is not None:
        (telemetry.CACHE_HITS if cache == "hit" else telemetry.CACHE_MISSES).inc()
        headers = {"X-Cache": cache}
    return RedirectResponse(url, status_code=302, headers=headers)
