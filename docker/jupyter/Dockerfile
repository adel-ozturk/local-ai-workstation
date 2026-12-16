FROM python@sha256:5b5fe805d367f8f5a359ded6ab2652b7f9a206453ee6ee789c0045ba6ec15016

WORKDIR /workspace
RUN pip install --no-cache-dir \
    jupyter-server==2.15.0 \
    ipykernel==6.29.5 \
    numpy==2.2.4 \
    pandas==2.2.3 \
    matplotlib==3.10.1 \
    scipy==1.15.2 \
    sympy==1.13.3 \
    pillow==11.1.0 \
    openpyxl==3.1.5 \
    seaborn==0.13.2 \
    requests==2.32.3 \
    pypdf==5.4.0

RUN useradd -m -u 1000 jupyter && mkdir -p /workspace && chown -R jupyter:jupyter /workspace
USER jupyter
EXPOSE 8888

CMD ["sh", "-c", "jupyter server --ip=0.0.0.0 --port=8888 --no-browser --ServerApp.token=${JUPYTER_TOKEN} --ServerApp.allow_origin='*' --ServerApp.root_dir=/workspace"]
