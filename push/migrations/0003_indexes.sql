-- Past days of per-address registration counts, for the daily cleanup.
CREATE INDEX registrations_by_day ON registrations (day);

-- Active handles by bundle ID, Apple environment, and last use.
CREATE INDEX handles_by_app_env_used ON handles (app, env, used);
