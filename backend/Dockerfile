FROM python:3.12-slim

RUN useradd --create-home appuser
USER appuser
WORKDIR /home/appuser

COPY app.py .

ENV PORT=8080
EXPOSE 8080

CMD ["python", "app.py"]
