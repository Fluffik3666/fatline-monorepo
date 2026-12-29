-- 0003's index on handles by app, environment and last use: nothing reads by those, and every send wrote it.
DROP INDEX IF EXISTS handles_by_app_env_used;
