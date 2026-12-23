"""short.example.com의 api: 단축 링크 생성, 조회(Redirect), 상태 확인."""
import os
import secrets
import string

from fastapi import FastAPI, HTTPException, Response
from fastapi.responses import PlainTextResponse, RedirectResponse
from pydantic import BaseModel, Field, HttpUrl

from . import __version__
from .storage import make_store

BASE_URL = os.environ.get("SHORT_BASE_URL", "https://short.example.com").rstrip("/")
CODE_CHARS = string.ascii_lowercase + string.digits
CODE_LEN = 6

app = FastAPI(title="short api", version=__version__)
store = make_store()
counters = {"links_created": 0, "redirects": 0, "cache_hits": 0, "cache_misses": 0}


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
    counters["links_created"] += 1
    return LinkOut(code=code, url=url, short_url=f"{BASE_URL}/{code}")


@app.get("/healthz")
def healthz() -> dict:
    return {"status": "ok"}


@app.get("/readyz")
def readyz(response: Response) -> dict:
    if not store.ping():
        response.status_code = 503
        return {"status": "not ready"}
    return {"status": "ready"}


@app.get("/metrics", response_class=PlainTextResponse)
def metrics() -> str:
    # Prometheus Text 형식의 최소 Counter. 수집 설정은 관측성을 다룰 때 더한다.
    return (
        f"short_links_created_total {counters['links_created']}\n"
        f"short_redirects_total {counters['redirects']}\n"
        f"short_cache_hits_total {counters['cache_hits']}\n"
        f"short_cache_misses_total {counters['cache_misses']}\n"
    )


@app.get("/links/{code}", response_model=LinkInfo)
def link_info(code: str) -> LinkInfo:
    info = store.info(code)
    if info is None:
        raise HTTPException(status_code=404, detail="unknown code")
    return LinkInfo(**info)


@app.get("/{code}")
def redirect(code: str) -> RedirectResponse:
    url, cache = store.lookup(code)
    if url is None:
        raise HTTPException(status_code=404, detail="unknown code")
    store.record_click(code)
    counters["redirects"] += 1
    headers = None
    if cache is not None:
        counters["cache_hits" if cache == "hit" else "cache_misses"] += 1
        headers = {"X-Cache": cache}
    return RedirectResponse(url, status_code=302, headers=headers)
