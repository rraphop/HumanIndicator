BEGIN IMMEDIATE;

ALTER TABLE market_snapshots ADD COLUMN calculated_at REAL;
ALTER TABLE market_snapshots ADD COLUMN data_cutoff_at REAL;

UPDATE market_snapshots
SET fear_greed_status = 'provisional_missing_data'
WHERE fear_greed_status = 'provisional';

UPDATE market_snapshots
SET fear_greed_status = 'carried_forward'
WHERE fear_greed_status = 'held';

UPDATE market_snapshots
SET fear_greed_score = 31.7,
    fear_greed_status = 'final',
    calculated_at = strftime('%s', 'now'),
    data_cutoff_at = 1785825000,
    data_source = '한국거래소 · 한국은행',
    component_metrics = CAST('[{"name":"S1 시장 모멘텀","score":53,"percentile":53,"sourceDate":"2026-08-04","source":"한국거래소","weight":0.14285714285714285},{"name":"S2 주가 강세","score":27,"percentile":27,"sourceDate":"2026-08-04","source":"한국거래소","weight":0.14285714285714285},{"name":"S3 시장 폭","score":94,"percentile":94,"sourceDate":"2026-08-04","source":"한국거래소","weight":0.14285714285714285},{"name":"S4 풋·콜 옵션 심리","score":10,"percentile":90,"sourceDate":"2026-08-04","source":"한국거래소","weight":0.14285714285714285},{"name":"S5 시장 변동성","score":5,"percentile":95,"sourceDate":"2026-08-04","source":"한국거래소","weight":0.14285714285714285},{"name":"S6 안전자산 수요","score":6,"percentile":6,"sourceDate":"2026-08-04","source":"한국거래소","weight":0.14285714285714285},{"name":"S7 신용위험 선호","score":27,"percentile":73,"sourceDate":"2026-08-04","source":"한국은행","weight":0.14285714285714285}]' AS BLOB)
WHERE day_key = '2026-08-04'
  AND (
      fear_greed_score = 43.9
      OR data_source LIKE '%missing_data_rule_carry_forward_from_2019-11-07_volume_PCR_backup%'
  );

COMMIT;
