# Built by tools/dev/playground.sh from its staging context, which holds
# app/ (this repository's examples) next to sdk-py/ (heals-dev/sdk-py). The
# SDK isn't published: it is installed from that copy.
# Python 3.15 on Debian 13 (OpenSSL 3.5): the SDK needs both for ML-KEM-1024.
FROM python:3.15-slim
COPY sdk-py /src/sdk-py
RUN --mount=type=cache,target=/root/.cache/pip pip install /src/sdk-py && rm -rf /src/sdk-py
COPY app/examples/polyglot-shop/payments/main.py /srv/main.py
USER 65532:65532
EXPOSE 8080
ENV PYTHONUNBUFFERED=1
ENTRYPOINT ["python", "/srv/main.py"]
