package main

import (
	"context"
	"time"
)

// A short, independent write keeps canceled HTTP requests observable. Failure to
// record a diagnostic must not change an order or its payment response.
func (s *server) paymentAlert(order, kind, channel, detail string, delay time.Duration) {
	if order == "" {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	_, err := s.db.ExecContext(ctx, `INSERT INTO payment_alerts(order_no,kind,channel,detail,amount_cents,ready_at)
        SELECT order_no,$2,$3,$4,amount_cents,clock_timestamp()+($5 * interval '1 second') FROM payment_orders WHERE order_no=$1
        ON CONFLICT(order_no,kind) DO UPDATE SET
          ready_at=CASE WHEN payment_alerts.dismissed THEN EXCLUDED.ready_at ELSE LEAST(payment_alerts.ready_at,EXCLUDED.ready_at) END,
          happened_at=CASE WHEN payment_alerts.dismissed THEN EXCLUDED.happened_at ELSE payment_alerts.happened_at END,
          dismissed=false,detail=EXCLUDED.detail
        WHERE (NOT payment_alerts.dismissed OR EXCLUDED.kind='handoff') AND payment_alerts.sent_at IS NULL`, order, kind, channel, detail, int(delay.Seconds()))
	if err != nil {
		s.logger.Warn("could not queue payment alert", "kind", kind)
	}
}

func (s *server) observedCashier(order, kind string) {
	if order == "" {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	_, err := s.db.ExecContext(ctx, `UPDATE payment_alerts SET dismissed=true WHERE order_no=$1 AND kind=$2 AND NOT dismissed AND sent_at IS NULL AND ready_at>clock_timestamp()`, order, kind)
	if err != nil {
		s.logger.Warn("could not record cashier arrival", "kind", kind)
	}
}

func (s *server) awaitHandoff(order, channel string) {
	s.paymentAlert(order, "handoff", channel, "点击付款后 90 秒仍未收到下一步页面的打开请求，也可能是用户退出。", 90*time.Second)
}
