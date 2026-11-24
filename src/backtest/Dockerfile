FROM public.ecr.aws/lambda/python:3.12

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1

WORKDIR ${LAMBDA_TASK_ROOT}

COPY build/requirements.lock.txt ./requirements.txt
RUN pip install --no-cache-dir -r requirements.txt

COPY src/common ./common
COPY src/optimizer ./optimizer
COPY src/backtest ./backtest
COPY config ./config

RUN python -c "import cvxpy" \
    && chown -R 1000:1000 ${LAMBDA_TASK_ROOT}

USER 1000

CMD ["backtest.handler.handler"]
