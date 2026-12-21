\set ON_ERROR_STOP on

-- 设置会话名称，方便在 pg_stat_activity 中查找。
SET application_name = 'perf_lab_cpu';

-- 禁用并行查询，让负载主要由一个 backend 执行。
SET max_parallel_workers_per_gather = 0;

-- 单条语句最多运行 180 秒。
SET statement_timeout = '180s';

-- 输出当前连接对应的 PostgreSQL backend PID。
SELECT pg_backend_pid();

-- 对一亿个整数计算 MD5，制造 CPU 负载。
SELECT sum(length(md5(g::text)))
FROM generate_series(1, 100000000) AS g;
