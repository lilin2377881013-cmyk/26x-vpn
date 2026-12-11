# -*- coding: utf-8 -*-
import json
import unittest
from unittest.mock import Mock
import payment_alerts as alerts


class DeliveryTest(unittest.TestCase):
    def setUp(self):
        self.event = dict(kind="paid", order_no="local-fixture", detail="收款已确认",
                          amount_cents=3000, usdt_units=5000001,
                          local_time="2026-12-11 17:10:00", channel="usdt")

    def test_ack_requires_message_receipt(self):
        db = Mock(side_effect=[[json.dumps(self.event)], []])
        send = Mock(return_value={"message_id": 12})
        alerts.deliver(123, send, db)
        self.assertIn("5.000001 USDT", send.call_args.args[1]["text"])
        self.assertEqual(db.call_args.kwargs, {"ord": "local-fixture", "kind": "paid"})
        db = Mock(return_value=[json.dumps(self.event)])
        with self.assertRaises(ValueError):
            alerts.deliver(123, lambda *args: {}, db)
        self.assertEqual(db.call_count, 1)
