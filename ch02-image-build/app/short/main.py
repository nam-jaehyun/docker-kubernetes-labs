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
counters = {"links_created": 0, "redirects": 0}


class LinkIn(BaseModel):
    url: HttpUrl
    code: str | None = Field(default=None, pattern=f"^[a-z0-9]{{{CODE_LEN}}}$")


class LinkOut(BaseModel):
    code: str
    url: str
    short_url: str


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
    )


@app.get("/{code}")
def redirect(code: str) -> RedirectResponse:
    url = store.get(code)
    if url is None:
        raise HTTPException(status_code=404, detail="unknown code")
    counters["redirects"] += 1
    return RedirectResponse(url, status_code=302)
