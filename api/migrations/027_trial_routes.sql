CREATE TABLE trial_endpoint_health (
    endpoint_id uuid PRIMARY KEY REFERENCES node_endpoints(id) ON DELETE CASCADE,
    consecutive_failures integer NOT NULL CHECK (consecutive_failures BETWEEN 0 AND 2),
    checked_at timestamptz NOT NULL
);

CREATE VIEW available_trial_endpoints AS
SELECT e.id AS endpoint_id, upper(n.region_code) AS region
FROM nodes n JOIN node_endpoints e ON e.node_id = n.id
LEFT JOIN trial_endpoint_health h ON h.endpoint_id = e.id
WHERE n.code <> 'hk-01' AND upper(n.region_code) IN ('HK', 'JP')
  AND n.status IN ('online', 'degraded') AND e.enabled AND e.protocol = 'vless_reality'
  AND coalesce(h.consecutive_failures,0) < 2
  AND node_monthly_quota_available(n.id, n.monthly_quota_bytes);

CREATE FUNCTION preferred_trial_region() RETURNS text LANGUAGE sql STABLE AS $$
    SELECT region FROM available_trial_endpoints ORDER BY (region='HK') DESC LIMIT 1
$$;
