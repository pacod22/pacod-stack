# pacod-stack-shots: the home page's screenshots (make shots). Playwright's image brings the
# browsers; its Python package, of the same version, is installed here. The script is mounted.
FROM mcr.microsoft.com/playwright/python:v1.63.0-noble@sha256:72bd171a9ffc2b4b59532aaa6210e21014d07093120dc25528870c0b840da1f0

RUN pip install --no-cache-dir --break-system-packages playwright==1.63.0

WORKDIR /work
