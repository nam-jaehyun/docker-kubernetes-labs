-- 실습용 링크 2만 개: u00001~u20000 → https://www.example.com/u/1~20000
-- 4단계 이후의 클릭(clicks.sh)은 이 링크들에 고르게 나뉜다
INSERT INTO links (code, url)
SELECT 'u' || lpad(g::text, 5, '0'), 'https://www.example.com/u/' || g
FROM generate_series(1, 20000) AS g
ON CONFLICT (code) DO NOTHING;
