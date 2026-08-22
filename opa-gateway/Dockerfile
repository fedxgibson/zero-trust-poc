FROM python:3.12-slim

WORKDIR /app

COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY app.py .

EXPOSE 4181

CMD ["gunicorn", "--bind", "0.0.0.0:4181", "--workers", "2", "app:app"]
