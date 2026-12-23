# link-controller Image: api와 같은 Python 3.13 슬림 Image, non-root(숫자 UID)
ARG PYTHON=3.13.18
FROM python:${PYTHON}-slim
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt && rm requirements.txt
WORKDIR /app
COPY controller.py .
USER 10001
ENTRYPOINT ["python", "-u", "controller.py"]
