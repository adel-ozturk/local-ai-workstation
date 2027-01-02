FROM python:3.15.3-slim-trixie@sha256:0f67aa500f18586fe4e9bb124c4431661e28e5254fddab76027fc8b8fc751b8a

WORKDIR /workspace
COPY requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir --require-hashes -r /tmp/requirements.txt \
    && rm -f /tmp/requirements.txt

RUN useradd -m -u 1000 jupyter && mkdir -p /workspace && chown -R jupyter:jupyter /workspace
USER jupyter
EXPOSE 8888

CMD ["python", "-c", "import os, sys; tok = os.environ.get('JUPYTER_TOKEN', '').strip(); sys.exit('JUPYTER_TOKEN must be set') if (not tok or tok.startswith(('REPLACE_WITH_', 'CHANGE_ME'))) else os.execvp('jupyter', ['jupyter', 'server', '--ip=0.0.0.0', '--port=8888', '--no-browser', '--ServerApp.root_dir=/workspace'])"]
