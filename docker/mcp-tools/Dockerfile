FROM python:3.12.16-slim-trixie@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016

WORKDIR /app
RUN pip install --no-cache-dir \
    mcp==1.30.0 \
    httpx==0.28.1 \
    beautifulsoup4==4.13.3 \
    google-re2==1.1.20261208 \
    tzdata==2025.2

COPY server.py /app/server.py

RUN useradd -m -u 1000 mcpuser \
    && mkdir -p /workspace \
    && chown -R root:root /app \
    && chmod 0555 /app \
    && chmod 0444 /app/server.py \
    && chown mcpuser:mcpuser /workspace

USER mcpuser
EXPOSE 8002
CMD ["python", "/app/server.py"]
