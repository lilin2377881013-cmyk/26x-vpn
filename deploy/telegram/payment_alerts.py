# -*- coding: utf-8 -*-
"""Deliver committed payment events to the paired Telegram private chat."""
import json
import logging
import subprocess
import time
from decimal import Decimal


def query(sql, **variables):
    args = ["psql", "-XAtq", "-w", "-v", "ON_ERROR_STOP=1"]
    for key, value in variables.items():
        args.extend(["-v", f"{key}={value}"])
    result = subprocess.run(args, input=sql, text=True, encoding="utf-8",
                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            check=True, timeout=8)
    return result.stdout.splitlines()


DUE = """SELECT row_to_json(a) FROM (
    SELECT order_no, kind, channel, detail, amount_cents, usdt_units,
           to_char(happened_at AT TIME ZONE 'Asia/Shanghai','YYYY-MM-DD HH24:MI:SS') AS local_time
    FROM payment_alerts WHERE ready_at<=now() AND NOT dismissed AND sent_at IS NULL
    ORDER BY ready_at, order_no, kind LIMIT 10) a"""
ACK = """UPDATE payment_alerts SET sent_at=clock_timestamp()
         WHERE order_no=:'ord' AND kind=:'kind' AND sent_at IS NULL;"""


def message(event):
    label = {"paid": "支付成功", "test": "支付通知测试",
             "open": "收银台打开未确认", "handoff": "支付跳转未确认"}.get(event["kind"], "支付异常")
    channel = {"selection": "官网收银台", "alipay": "支付宝", "usdt": "USDT · TRC20"}.get(event["channel"], "支付检测")
    lines = [f"26x · {label}", f"{event['local_time']}（北京时间）", channel, event["detail"]]
    if event["kind"] != "test":
        amount = Decimal(event["amount_cents"]) / 100
        lines += [f"订单金额 ¥{amount:.2f}", f"订单号 {event['order_no']}"]
        if event.get("usdt_units") is not None:
            lines.append(f"实际到账 {Decimal(event['usdt_units']) / 1000000:.6f} USDT")
    return "\n".join(lines)


def deliver(chat, send, execute=query):
    for line in execute(DUE):
        event = json.loads(line)
        result = send("sendMessage", {"chat_id": chat, "text": message(event)})
        if not result.get("message_id"):
            raise ValueError("missing Telegram receipt")
        execute(ACK, ord=event["order_no"], kind=event["kind"])


def run(open_db, setting, send):
    delay = 3
    while True:
        try:
            db = open_db()
            try:
                chat = setting(db, "pay_chat")
            finally:
                db.close()
            if chat:
                deliver(chat, send)
            delay = 3
        except Exception as err:
            logging.warning("Payment notification retry (%s)", type(err).__name__)
            delay = max(min(120, delay * 2), getattr(err, "delay", 0))
        time.sleep(delay)


def checkout_available():
    import urllib.request
    with urllib.request.urlopen("https://26xvpn.com/api/v1/plans", timeout=5) as response:
        return response.status == 200 and bool(json.load(response).get("items"))


def monitor_entry(open_db, setting, send):
    failures = 0
    while True:
        try:
            try:
                ok = checkout_available()
            except (OSError, ValueError):
                ok = False
            failures = 0 if ok else failures + 1
            db = open_db()
            try:
                chat = setting(db, "pay_chat")
                previous = setting(db, "pay_entry", "up")
                state = "up" if ok else "down"
                if chat and state != previous and (ok or failures >= 2):
                    text = ("26x · 支付入口恢复\n官网套餐接口已恢复响应。" if ok else
                            "26x · 支付入口异常\n官网套餐接口连续两次探测失败，用户可能无法发起充值。")
                    result = send("sendMessage", {"chat_id": chat, "text": text})
                    if result.get("message_id"):
                        with db:
                            db.execute("INSERT OR REPLACE INTO settings VALUES ('pay_entry',?)", (state,))
            finally:
                db.close()
        except Exception as err:
            logging.warning("Payment entry monitor retry (%s)", type(err).__name__)
        time.sleep(30)
