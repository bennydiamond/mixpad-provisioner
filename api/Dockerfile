FROM python:3.12-alpine
WORKDIR /app
COPY server.py /app/server.py
# Served packages are bind-mounted at /packages by compose.
EXPOSE 80
ENTRYPOINT ["python3", "/app/server.py"]
