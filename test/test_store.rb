require 'minitest/autorun'
require 'securerandom'
require 'traderspost/relay'
require_relative '../lib/postgres' if ENV.key?('TEST_DATABASE_URL')

# The store in memory and, with TEST_DATABASE_URL, the one in PostgreSQL. Add yours: all must do the same.
class StoreTest < Minitest::Test
  def test_the_one_in_memory
    store = TradersPost::Relay::MemoryStore.new
    keeps_what_it_should(store)
    claims(store)
  end

  def test_the_one_in_postgres
    address = ENV.fetch('TEST_DATABASE_URL') { skip 'TEST_DATABASE_URL is not set.' }
    # Processes that start at the same time.
    stores = together(5) { Postgres.new(address).tap(&:open) }
    keeps_what_it_should(stores[0])
    claims(stores[0])
  ensure
    stores&.each(&:close)
  end

  def test_a_lost_connection_to_postgres_is_made_again
    address = ENV.fetch('TEST_DATABASE_URL') { skip 'TEST_DATABASE_URL is not set.' }
    store = Postgres.new("#{address}#{address.include?('?') ? '&' : '?'}application_name=lost")
    store.open
    other = PG.connect(address)
    other.exec("SELECT pg_terminate_backend(pid, 5000) FROM pg_stat_activity WHERE application_name = 'lost'")
    assert_nil store.get('none')
  ensure
    other&.close
    store&.close
  end

  private

  def keeps_what_it_should(store)
    key = "test/#{SecureRandom.hex(8)}/"
    assert_nil store.get("#{key}a")
    bytes = "#{SecureRandom.bytes(2000)}\0'\\".b
    store.put("#{key}a", 'one', Time.now + 3600)
    store.put("#{key}a", bytes, Time.now + 3600)
    store.put("#{key}old", 'gone', Time.now - 1)
    assert_equal bytes, store.get("#{key}a")
    assert_nil store.get("#{key}old")
    assert_equal ["#{key}a"], store.keys(key)
    refute store.delete("#{key}old")
    # Of many at the same time one takes it, and one gets the claim.
    assert_equal(1, together(20) { store.delete("#{key}a") }.count(true))
    assert_equal(1, together(20) { |i| store.claim("#{key}a", "holder #{i}", 3600) }.count(true))
    assert_nil store.get("#{key}a") # a claim is not a value
  end

  # A claim can be longer, given back and run out.
  def claims(store)
    key = "test/#{SecureRandom.hex(8)}"
    [['one', 3600, true], ['two', 3600, false], ['two', 0, false], ['one', 3600, true], ['one', 0, true],
     ['two', 0.3, true], ['one', 3600, false]].each_with_index do |(holder, seconds, gets), i|
      assert_equal gets, store.claim(key, holder, seconds), "Step #{i}"
    end
    sleep 0.4
    assert store.claim(key, 'one', 3600)
  end

  def together(count, &)
    Array.new(count) { |i| Thread.new(i, &) }.map(&:value)
  end
end
