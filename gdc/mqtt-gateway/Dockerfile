FROM python:3.9-slim

WORKDIR /app

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY gateway.py .

# Run as non-root user for security
RUN useradd -m appuser
USER appuser

# Environment variables will be provided by K8s
CMD ["python", "-u", "gateway.py"]
