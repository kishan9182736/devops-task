import json
import logging
import os
import sys
import time

import uvicorn
from fastapi import FastAPI, HTTPException, Request, Response
from prometheus_client import CONTENT_TYPE_LATEST, Counter, Histogram, generate_latest

PORT = int(os.getenv("PORT", "8000"))
LOG_LEVEL = os.getenv("LOG_LEVEL", "INFO").upper()
ENVIRONMENT = os.getenv("ENVIRONMENT", "local")
APP_VERSION = os.getenv("APP_VERSION", "1.0.0")
ENABLE_FAULTS = os.getenv("ENABLE_FAULTS", "false").lower() == "true"


class JsonFormatter(logging.Formatter):
    def format(self, record):
        data = {
            "time": self.formatTime(record, "%Y-%m-%dT%H:%M:%S%z"),
            "level": record.levelname,
            "message": record.getMessage(),
            "env": ENVIRONMENT,
        }
        data.update(getattr(record, "fields", {}))
        return json.dumps(data)


handler = logging.StreamHandler(sys.stdout)
handler.setFormatter(JsonFormatter())
logger = logging.getLogger("app")
logger.setLevel(LOG_LEVEL)
logger.addHandler(handler)
logger.propagate = False

REQUESTS = Counter("http_requests_total", "Total requests", ["method", "path", "status"])
ERRORS = Counter("http_errors_total", "Total 5xx errors", ["method", "path"])
LATENCY = Histogram(
    "http_request_duration_seconds", "Request latency", ["method", "path"]
)

app = FastAPI()


@app.middleware("http")
async def observe(request: Request, call_next):
    start = time.perf_counter()
    status = 500
    try:
        response = await call_next(request)
        status = response.status_code
        return response
    finally:
        duration = time.perf_counter() - start
        route = request.scope.get("route")
        path = route.path if route else "unmatched"  # low cardinality
        REQUESTS.labels(request.method, path, str(status)).inc()
        LATENCY.labels(request.method, path).observe(duration)
        if status >= 500:
            ERRORS.labels(request.method, path).inc()
        logger.log(
            logging.ERROR if status >= 500 else logging.INFO,
            "request",
            extra={"fields": {
                "method": request.method,
                "path": path,
                "status": status,
                "duration_ms": round(duration * 1000, 2),
            }},
        )


@app.get("/")
def root():
    return {"message": "Hello from DevOps Task!", "status": "running", "version": APP_VERSION}


@app.get("/health")
def health():
    return {"status": "ok"}


if ENABLE_FAULTS:
    # Test-only endpoint, off by default. Used to demonstrate alerting and troubleshooting.
    @app.get("/error")
    def error():
        raise HTTPException(status_code=500, detail="simulated failure")


@app.get("/metrics")
def metrics():
    return Response(generate_latest(), media_type=CONTENT_TYPE_LATEST)


if __name__ == "__main__":
    # uvicorn handles SIGTERM: stops accepting new requests, finishes in-flight ones, exits
    uvicorn.run(app, host="0.0.0.0", port=PORT, log_config=None, access_log=False)
