FROM python@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016

WORKDIR /app
RUN pip install --no-cache-dir \
    mcp==1.30.0 \
    httpx==0.28.1 \
    beautifulsoup4==4.13.3 \
    tzdata==2025.2

COPY server.py /app/server.py

RUN useradd -m -u 1000 mcpuser && mkdir -p /workspace && chown -R mcpuser:mcpuser /app
USER mcpuser
EXPOSE 8002
CMD ["python", "/app/server.py"]
