ARG PYTHON=3.13.18

FROM python:${PYTHON} AS build
RUN python -m venv /opt/venv
COPY requirements.txt .
RUN /opt/venv/bin/pip install --no-cache-dir -r requirements.txt

FROM python:${PYTHON}-slim
RUN useradd --system --uid 10001 app
COPY --from=build /opt/venv /opt/venv
WORKDIR /app
COPY short/ ./short/
ENV PATH=/opt/venv/bin:$PATH
# 이름(app) 대신 숫자 UID를 적어야 runAsNonRoot가 Image만 보고 non-root임을 확인할 수 있다
USER 10001
EXPOSE 8000
ENTRYPOINT ["uvicorn", "short.main:app"]
CMD ["--host", "0.0.0.0", "--port", "8000"]
