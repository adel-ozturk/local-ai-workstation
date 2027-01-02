FROM python:3.15.3-slim-trixie@sha256:0f67aa500f18586fe4e9bb124c4431661e28e5254fddab76027fc8b8fc751b8a

WORKDIR /app
COPY requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir --require-hashes -r /tmp/requirements.txt \
    && rm -f /tmp/requirements.txt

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
