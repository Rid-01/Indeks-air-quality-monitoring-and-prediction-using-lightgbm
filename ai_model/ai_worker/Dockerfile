FROM python:3.11-slim

WORKDIR /app

# Install libgomp1 required by LightGBM on Debian/Ubuntu slim images
RUN apt-get update && apt-get install -y --no-install-recommends \
    libgomp1 \
    && rm -rf /var/lib/apt/lists/*

COPY ai_worker/requirements.txt ./requirements.txt
RUN pip install --no-cache-dir -r requirements.txt

COPY config /config
COPY ai_worker /app

ENV THRESHOLDS_PATH=/config/thresholds.json
ENV API_HOST=0.0.0.0
ENV API_PORT=8000

EXPOSE 8000

CMD ["python", "-m", "app.main"]
