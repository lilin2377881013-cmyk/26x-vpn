-- A pending observation becomes deliverable only after its deadline.
CREATE TABLE payment_alerts (
    order_no text NOT NULL, kind text NOT NULL, channel text NOT NULL,
    detail text NOT NULL, amount_cents bigint NOT NULL, usdt_units bigint,
    happened_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    ready_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    dismissed boolean NOT NULL DEFAULT false, sent_at timestamptz,
    PRIMARY KEY(order_no,kind)
);
CREATE INDEX payment_alerts_due ON payment_alerts(ready_at) WHERE NOT dismissed AND sent_at IS NULL;

CREATE FUNCTION track_payment_order() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'INSERT' AND NEW.payment_channel = 'selection' THEN
        INSERT INTO payment_alerts(order_no,kind,channel,detail,amount_cents,ready_at)
        VALUES(NEW.order_no,'open','selection','生成收银台链接 90 秒后仍未收到打开请求，也可能是用户退出。',NEW.amount_cents,clock_timestamp()+interval '90 seconds');
    END IF;
    IF NEW.payment_channel='alipay' AND NEW.provider_order_no IS NULL AND NEW.paid_at IS NULL THEN
        INSERT INTO payment_alerts(order_no,kind,channel,detail,amount_cents,ready_at)
        VALUES(NEW.order_no,'code','alipay','请求支付宝通道 20 秒后仍未取得通道单号。',NEW.amount_cents,clock_timestamp()+interval '20 seconds')
        ON CONFLICT DO NOTHING;
    END IF;
    IF NEW.provider_order_no IS NOT NULL AND TG_OP = 'UPDATE' AND OLD.provider_order_no IS NULL THEN
        UPDATE payment_alerts SET dismissed=true WHERE order_no=NEW.order_no AND kind='code' AND ready_at>clock_timestamp();
    END IF;
    IF NEW.paid_at IS NOT NULL AND NEW.subscription_id IS NOT NULL AND (TG_OP='INSERT' OR OLD.paid_at IS NULL) THEN
        UPDATE payment_alerts SET dismissed=true WHERE order_no=NEW.order_no AND kind IN ('open','handoff') AND ready_at>clock_timestamp();
        INSERT INTO payment_alerts(order_no,kind,channel,detail,amount_cents,usdt_units)
        VALUES(NEW.order_no,'paid',NEW.payment_channel,'收款已确认，会员已开通或续期。',NEW.amount_cents,
            (SELECT amount_units FROM usdt_invoices WHERE order_no=NEW.order_no))
        ON CONFLICT DO NOTHING;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER payment_order_alert AFTER INSERT OR UPDATE OF payment_channel,provider_order_no,paid_at ON payment_orders
FOR EACH ROW EXECUTE FUNCTION track_payment_order();
