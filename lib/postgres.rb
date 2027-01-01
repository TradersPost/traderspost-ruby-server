require 'connection_pool'
require 'pg'

# Keeps the sign-ins in PostgreSQL. To keep them somewhere else, write the five methods of `get`, `put`, `delete`,
# `keys` and `claim` for it and give that in bin/app.
#
# Values and claims are in one table. What it gets is encrypted already. The times are those of the database, which all
# processes share. Whoever waits for the database waits alone: each has a connection of their own meanwhile.
class Postgres
  CONNECTIONS = 10
  # In seconds. The relay gives up after 10.
  PATIENCE = 5

  # @param address [String] such as `postgres://user:password@host:5432/name`
  def initialize(address)
    @database = ConnectionPool.new(size: CONNECTIONS, timeout: PATIENCE) do
      # What PostgreSQL remarks, such as that the table is there, is no news.
      PG.connect(address, connect_timeout: PATIENCE, tcp_user_timeout: PATIENCE * 1000).tap do |one|
        one.set_notice_processor { nil }
      end
    end
  end

  # Makes the table.
  def open
    @database.with do |one|
      one.transaction do
        # For processes that start at the same time.
        one.exec("SELECT pg_advisory_xact_lock(hashtext('traderspost_server'))")
        one.exec('CREATE TABLE IF NOT EXISTS traderspost_server ' \
                 '(key text PRIMARY KEY, value bytea, holder text, ends timestamptz NOT NULL)')
        one.exec('CREATE INDEX IF NOT EXISTS traderspost_server_ends ON traderspost_server (ends)')
      end
    end
  end

  def close
    @database.shutdown(&:close)
  end

  def get(key)
    first('SELECT value FROM traderspost_server WHERE key = $1 AND ends > now()', [key], 1)
  end

  def put(key, value, ends)
    ask("DELETE FROM traderspost_server WHERE ends < now() - interval '1 minute'")
    ask(<<~SQL, [key, { value: value, format: 1 }, ends.to_f])
      INSERT INTO traderspost_server (key, value, ends) VALUES ($1, $2, to_timestamp($3))
      ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value, ends = EXCLUDED.ends
    SQL
  end

  def delete(key)
    first('DELETE FROM traderspost_server WHERE key = $1 RETURNING ends > now()', [key]) == 't'
  end

  def keys(prefix)
    ask('SELECT key FROM traderspost_server WHERE starts_with(key, $1) AND ends > now()', [prefix]).column_values(0)
  end

  # It is one statement, so that two processes cannot both get the key.
  def claim(key, holder, seconds)
    ask(<<~SQL, [key, holder, seconds]).cmd_tuples == 1
      INSERT INTO traderspost_server AS held (key, holder, ends)
      VALUES ('claim ' || $1::text, $2, now() + make_interval(secs => $3))
      ON CONFLICT (key) DO UPDATE SET holder = EXCLUDED.holder, ends = EXCLUDED.ends
      WHERE held.holder = EXCLUDED.holder OR held.ends <= now()
    SQL
  end

  private

  def first(query, values, format = 0)
    found = ask(query, values, format)

    found.getvalue(0, 0) if found.ntuples.positive?
  end

  # It asks once: an answer that was lost may have been a yes.
  def ask(query, values = [], format = 0)
    @database.with do |one|
      one.reset if lost?(one)
      one.exec_params(query, values, format)
    end
  end

  # Whether the database closed the connection while nobody used it.
  def lost?(connection)
    connection.check_socket

    connection.status != PG::CONNECTION_OK
  rescue PG::Error
    true
  end
end
