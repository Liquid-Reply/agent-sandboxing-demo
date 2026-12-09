FROM python:3.14-slim

ARG KUBECTL_VERSION=v1.36.6
ARG TARGETARCH=amd64

RUN apt-get update \
 && apt-get install -y --no-install-recommends git curl ca-certificates \
 && rm -rf /var/lib/apt/lists/* \
 && curl -fsSLo /usr/local/bin/kubectl "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/${TARGETARCH}/kubectl" \
 && chmod 755 /usr/local/bin/kubectl \
 && kubectl version --client

COPY requirements.txt /app/
RUN pip install --no-cache-dir -r /app/requirements.txt
COPY backend.py /app/

RUN useradd -m -u 1000 backend
USER backend
ENV PYTHONUNBUFFERED=1
CMD ["python3", "/app/backend.py"]
