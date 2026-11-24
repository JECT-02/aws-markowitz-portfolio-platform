FROM public.ecr.aws/lambda/python:3.12

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1

WORKDIR ${LAMBDA_TASK_ROOT}

COPY build/requirements.lock.txt ./requirements.txt
RUN pip install --no-cache-dir -r requirements.txt

COPY src/common ./common
COPY src/ingest ./ingest
COPY src/clean ./clean
COPY config ./config

RUN python -c "import clean.handler" \
    && chown -R 1000:1000 ${LAMBDA_TASK_ROOT}

USER 1000

CMD ["clean.handler.handler"]
