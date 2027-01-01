FROM python:3.12.16-slim-trixie@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016

WORKDIR /workspace
COPY requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir --require-hashes -r /tmp/requirements.txt \
    && rm -f /tmp/requirements.txt

RUN useradd -m -u 1000 jupyter && mkdir -p /workspace && chown -R jupyter:jupyter /workspace
USER jupyter
EXPOSE 8888

CMD ["python", "-c", "import os, sys; tok = os.environ.get('JUPYTER_TOKEN', '').strip(); sys.exit('JUPYTER_TOKEN must be set') if (not tok or tok.startswith(('REPLACE_WITH_', 'CHANGE_ME'))) else os.execvp('jupyter', ['jupyter', 'server', '--ip=0.0.0.0', '--port=8888', '--no-browser', '--ServerApp.root_dir=/workspace'])"]
