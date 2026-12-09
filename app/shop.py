import json
from contextlib import asynccontextmanager, contextmanager
from os import environ
from typing import Annotated
from uuid import uuid4

import boto3
import httpx
import pymysql
from botocore.config import Config
from botocore.exceptions import BotoCoreError, ClientError
from fastapi import FastAPI
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field


class Order(BaseModel):
    user: Annotated[str, Field(min_length=1, max_length=32)]
    product: Annotated[str, Field(min_length=1, max_length=32)]
    qty: Annotated[int, Field(strict=True, gt=0, le=2147483647)]


@contextmanager
def cursor():
    ca = environ.get("DB_CA")
    with pymysql.connect(
        host=environ["DB_HOST"], port=int(environ.get("DB_PORT", 3306)),
        database=environ["DB_NAME"], user=environ["DB_USER"], password=environ["DB_PASSWORD"],
        ssl_ca=ca, ssl_verify_cert=bool(ca), ssl_verify_identity=bool(ca),
        autocommit=True, connect_timeout=5, read_timeout=5, write_timeout=5,
    ) as connection, connection.cursor() as db:
        yield db


@asynccontextmanager
async def lifespan(app):
    with cursor() as db:
        db.execute("""
            CREATE TABLE IF NOT EXISTS orders (
                order_id CHAR(32) PRIMARY KEY,
                user_id VARCHAR(32) NOT NULL,
                product VARCHAR(32) NOT NULL,
                qty INT UNSIGNED NOT NULL,
                status ENUM('PENDING', 'CONFIRMED', 'FAILED') NOT NULL
            ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
        """)
    app.state.s3 = boto3.client("s3", config=Config(
        connect_timeout=5, read_timeout=5, retries={"total_max_attempts": 2},
    ))
    yield


app = FastAPI(lifespan=lifespan)


def call(service, method, path, body=None):
    return httpx.request(method, environ[service + "_URL"].rstrip("/") + path, json=body, timeout=5)


def set_status(order_id, status):
    with cursor() as db:
        db.execute("UPDATE orders SET status = %s WHERE order_id = %s", (status, order_id))


def error(code, name):
    return JSONResponse({"error": name}, status_code=code)


@app.exception_handler(httpx.HTTPError)
@app.exception_handler(BotoCoreError)
@app.exception_handler(ClientError)
@app.exception_handler(pymysql.MySQLError)
async def unavailable(request, exc):
    return error(503, "service_unavailable")


@app.get("/health")
def health():
    with cursor() as db:
        db.execute("SELECT 1")
    return {"status": "ok"}


@app.post("/orders", status_code=201)
def buy(order: Order, naive: bool = False):
    order_id = uuid4().hex
    with cursor() as db:
        db.execute(
            "INSERT INTO orders (order_id, user_id, product, qty, status) "
            "VALUES (%s, %s, %s, %s, 'PENDING')",
            (order_id, order.user, order.product, order.qty),
        )

    goods = {"product": order.product, "qty": order.qty}
    reserve_path = "/reserve?naive=true" if naive else "/reserve"
    reserved = call("WAREHOUSE", "POST", reserve_path, goods)
    if reserved.status_code == 409:
        set_status(order_id, "FAILED")
        return error(409, "out_of_stock")
    unit_price = reserved.raise_for_status().json()["unit_price"]
    amount = order.qty * unit_price

    try:
        paid = call("BANK", "POST", "/debit", {"user": order.user, "amount": amount})
    except (httpx.ConnectError, httpx.ConnectTimeout):
        call("WAREHOUSE", "POST", "/release", goods).raise_for_status()
        set_status(order_id, "FAILED")
        raise
    if paid.status_code == 402:
        call("WAREHOUSE", "POST", "/release", goods).raise_for_status()
        set_status(order_id, "FAILED")
        return error(402, "insufficient_funds")

    # Якщо результат списання невідомий, замовлення залишається PENDING.
    paid.raise_for_status()
    result = {"order_id": order_id, "status": "CONFIRMED"}
    receipt = {**result, "user": order.user, **goods, "unit_price": unit_price, "amount": amount}
    app.state.s3.put_object(
        Bucket=environ["RECEIPTS_BUCKET"], Key=f"receipts/{order_id}.json",
        Body=json.dumps(receipt).encode(), ContentType="application/json",
    )
    set_status(order_id, "CONFIRMED")
    return result


@app.get("/orders/{order_id}")
def get_order(order_id: str):
    with cursor() as db:
        db.execute("SELECT user_id, product, qty, status FROM orders WHERE order_id = %s", (order_id,))
        row = db.fetchone()
    if row is None:
        return error(404, "order_not_found")
    user, product, qty, status = row
    return {"order_id": order_id, "user": user, "product": product, "qty": qty, "status": status}


@app.get("/state")
def state():
    stock = call("WAREHOUSE", "GET", "/state").raise_for_status().json()["stock"]
    balances = call("BANK", "GET", "/state").raise_for_status().json()["balances"]
    with cursor() as db:
        db.execute("SELECT status, COUNT(*) FROM orders GROUP BY status")
        orders = {"CONFIRMED": 0, "FAILED": 0, "PENDING": 0, **dict(db.fetchall())}
    return {"stock": stock, "balances": balances, "orders": orders}


@app.post("/admin/reset")
def reset():
    for service in ("WAREHOUSE", "BANK"):
        call(service, "POST", "/admin/reset").raise_for_status()
    with cursor() as db:
        db.execute("DELETE FROM orders")
    return {"status": "ok"}
