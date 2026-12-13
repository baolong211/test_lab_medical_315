FROM python:3.11-slim

RUN pip install --no-cache-dir \
    "psycopg2-binary==2.9.10" \
    boto3

WORKDIR /app
COPY his_exporter.py alert_sink.py watchdog_b.py /app/

CMD ["python3", "/app/his_exporter.py"]
