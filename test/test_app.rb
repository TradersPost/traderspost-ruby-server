require 'minitest/autorun'
require 'rack/mock_request'
require_relative '../lib/app'
require_relative '../lib/settings'

class AppTest < Minitest::Test
  # What the client may call, and what is next to it.
  def test_the_client_may_read_and_not_trade
    assert allowed?('GET', '/v1/connection-accounts/a/positions/BTC%2FUSD')
    assert allowed?('POST', '/v1/streaming/sessions')
    refute allowed?('POST', '/v1/connection-accounts/a/orders')
    refute allowed?('DELETE', '/v1/strategies/a')
    refute allowed?('GET', '/v1/../oauth/token')
  end

  def test_a_call_of_your_own_needs_a_sign_in
    server = App.new.server(Settings.new({}))
    assert_equal 401, Rack::MockRequest.new(server).get('/hello').status
  end

  def test_the_environment_says_how_it_runs
    settings = Settings.new({ 'PORT' => '9000', 'ALWAYS_ON' => 'true', 'SECRET' => '' }, demo: true)
    assert_equal 'http://127.0.0.1:9000', settings.address
    assert_equal ['http://127.0.0.1:8898', true, nil], settings.relay.values_at(:api, :always_on, :secret)
    assert_equal ['https://api.traderspost.io', false], Settings.new({}).relay.values_at(:api, :always_on)
  end

  private

  def allowed?(method, path)
    App::ALLOWED.any? { |one, pattern| one == method && path.match?(/\A(?:#{pattern})\z/) }
  end
end
