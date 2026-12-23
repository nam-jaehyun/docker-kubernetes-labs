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
USER app
EXPOSE 8000
ENTRYPOINT ["uvicorn", "short.main:app"]
CMD ["--host", "0.0.0.0", "--port", "8000"]
