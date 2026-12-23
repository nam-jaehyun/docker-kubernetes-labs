"""관측성: Prometheus 지표, JSON Log, OpenTelemetry Trace.

지표   : /metrics에 HELP·TYPE 줄이 있는 Prometheus Text 형식으로 내보낸다.
Log   : SHORT_LOG_FORMAT=json(기본값)이면 요청마다 JSON 한 줄을 stdout에 쓴다(trace_id 포함).
         text면 1.1.0처럼 uvicorn의 접속 Log를 그대로 쓴다.
Trace: OTEL_EXPORTER_OTLP_ENDPOINT(예: http://otel-collector:4318)를 줄 때만 켠다.
         주지 않으면 SDK를 올리지 않으므로 Collector 없이도 그대로 동작한다.
"""
import json
import logging
import os
import sys
from datetime import datetime, timezone

from opentelemetry import trace
from prometheus_client import Counter, Histogram, disable_created_metrics
from starlette.routing import Match

disable_created_metrics()

REQUESTS = Counter("short_http_requests", "HTTP requests handled, by route template and status code",
                   ["route", "code"])
LATENCY = Histogram("short_http_request_duration_seconds", "HTTP request duration in seconds, by route template",
                    ["route"], buckets=(0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5))
LINKS_CREATED = Counter("short_links_created", "Short links created")
REDIRECTS = Counter("short_redirects", "Redirects served")
CACHE_HITS = Counter("short_cache_hits", "Redirect lookups answered by the cache")
CACHE_MISSES = Counter("short_cache_misses", "Redirect lookups that missed the cache")

QUIET_PATHS = ("/healthz", "/readyz", "/metrics")   # Probe와 수집 요청은 Log·Trace에 남기지 않는다
SLOW_SECONDS = 1.0
LOG_JSON = os.environ.get("SHORT_LOG_FORMAT", "json").lower() == "json"
log = logging.getLogger("short")


class JsonFormatter(logging.Formatter):
    def format(self, record: logging.LogRecord) -> str:
        out = {
            "time": datetime.fromtimestamp(record.created, timezone.utc)
                            .isoformat(timespec="milliseconds").replace("+00:00", "Z"),
            "level": record.levelname.lower(),
            "logger": record.name,
            "msg": record.getMessage(),
        }
        out.update(getattr(record, "fields", {}))
        if record.exc_info:
            out["exc"] = self.formatException(record.exc_info)   # 여러 줄 traceback도 JSON 한 줄 안에
        return json.dumps(out, ensure_ascii=False)


def setup_logging() -> None:
    if not LOG_JSON:
        return
    handler = logging.StreamHandler(sys.stdout)
    handler.setFormatter(JsonFormatter())
    root = logging.getLogger()                 # Library(psycopg 풀, OpenTelemetry 등)의 경고도 같은 형식으로
    root.handlers = [handler]
    root.setLevel(logging.WARNING)
    for name in ("uvicorn", "uvicorn.error"):
        lg = logging.getLogger(name)
        lg.handlers = [handler]
        lg.propagate = False
    logging.getLogger("short").setLevel(logging.INFO)
    logging.getLogger("uvicorn.access").disabled = True   # 접속 Log는 아래 observe()가 JSON으로 쓴다


def setup_tracing(app, version: str) -> bool:
    if not os.environ.get("OTEL_EXPORTER_OTLP_ENDPOINT") or \
            os.environ.get("OTEL_SDK_DISABLED", "").lower() == "true":
        return False
    from opentelemetry.exporter.otlp.proto.http.trace_exporter import OTLPSpanExporter
    from opentelemetry.instrumentation.fastapi import FastAPIInstrumentor
    from opentelemetry.instrumentation.psycopg import PsycopgInstrumentor
    from opentelemetry.instrumentation.redis import RedisInstrumentor
    from opentelemetry.sdk.resources import Resource
    from opentelemetry.sdk.trace import TracerProvider
    from opentelemetry.sdk.trace.export import BatchSpanProcessor

    resource = Resource.create({"service.name": os.environ.get("OTEL_SERVICE_NAME", "api"),
                                "service.version": version})
    provider = TracerProvider(resource=resource)
    provider.add_span_processor(BatchSpanProcessor(OTLPSpanExporter()))   # 주소는 OTEL_EXPORTER_OTLP_* 환경 변수
    trace.set_tracer_provider(provider)
    PsycopgInstrumentor().instrument()     # 저장소가 연결을 만들기 전에 불러야 한다
    RedisInstrumentor().instrument()
    FastAPIInstrumentor.instrument_app(app, excluded_urls="healthz,readyz,metrics",
                                       exclude_spans=["receive", "send"])   # 요청 하나에 서버 Span 하나
    return True


def quiet():
    """요청 밖의 db 호출(Probe의 SELECT 1, 시작할 때의 CREATE TABLE)이 Trace로 남지 않게 계측을 잠시 끈다."""
    from opentelemetry.instrumentation.utils import suppress_instrumentation
    return suppress_instrumentation()


def route_of(app, scope) -> str:
    """지표 Label에는 실제 경로(/a1b2c3)가 아니라 경로 틀(/{code})을 쓴다."""
    for r in app.router.routes:
        match, _ = r.matches(scope)
        if match == Match.FULL:
            return getattr(r, "path", "other")
    return "other"


def trace_id_of(request) -> str | None:
    ctx = trace.get_current_span().get_span_context()
    if ctx.is_valid:
        return format(ctx.trace_id, "032x")
    parts = request.headers.get("traceparent", "").split("-")   # SDK를 끈 경우: 받은 Header의 trace-id
    if len(parts) == 4 and len(parts[1]) == 32:
        return parts[1]
    return None


def observe(request, route: str, status: int, seconds: float) -> None:
    REQUESTS.labels(route=route, code=str(status)).inc()
    LATENCY.labels(route=route).observe(seconds)
    if not LOG_JSON or request.url.path in QUIET_PATHS:
        return
    fields = {"method": request.method, "path": request.url.path, "route": route, "status": status,
              "duration_ms": round(seconds * 1000), "trace_id": trace_id_of(request)}
    log.log(logging.WARNING if seconds >= SLOW_SECONDS else logging.INFO, "request", extra={"fields": fields})
