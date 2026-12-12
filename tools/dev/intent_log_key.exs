# DEV ONLY (tools/dev/env.sh, dev_db_old_key): exits 3 when the dev
# database's intent log was chained with the tests' published key, the one
# the dev healer used before tools/dev/keys/intent_log.key; 0 otherwise (no
# database or log yet, the dev key, or any other key, which is left alone).
# Run from apps/healer: mix run --no-start ../../tools/dev/intent_log_key.exs
published = "heals-dev-only-intent-log-key-not-for-production"
repo = Application.get_env(:healer, Healer.Repo, [])

unless Mix.env() == :dev and repo[:database] == "heals_dev" and is_nil(repo[:url]) and
         repo[:port] in [nil, 5433] do
  IO.puts(:stderr, "intent_log_key.exs: the default dev database only (heals_dev, MIX_ENV=dev)")
  System.halt(2)
end

{:ok, _} = Application.ensure_all_started(:ecto_sql)
{:ok, _} = Application.ensure_all_started(:postgrex)
Logger.configure(level: :error)

result =
  try do
    {:ok, _} = Healer.Repo.start_link(pool_size: 1)
    Healer.Healing.IntentLog.first_keyed_with?(published)
  rescue
    # No database or no intent log yet: nothing was written with any key.
    _ -> :empty
  catch
    :exit, _ -> :empty
  end

System.halt(if result == true, do: 3, else: 0)
