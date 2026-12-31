require 'minitest/autorun'
require 'puma'
require 'puma/server'
require 'zlib'
require_relative '../lib/app'

HERE = 'http://server.test'.freeze
CLIENT = 'com.example.app://signed-in'.freeze
VERIFIER = 'v' * 43
ACCOUNT = {
  'id' => '00000000-0000-4000-b000-000000000001',
  'name' => 'Test account',
  'status' => 'paid',
  'timezone' => 'America/New_York',
  'is_active' => true
}.freeze

# Answers as TradersPost does. Each sign-in and each renewal gives new tokens, and a refresh token works once.
class FakeTradersPost
  Call = Struct.new(:path, :query, :headers, :body)

  attr_reader :calls, :address
  attr_accessor :lasts, :answers, :ended, :packed

  def initialize
    @calls = []
    @count = 0
    @refresh_tokens = []
    @lasts = 3600
    @answers = true
    @lock = Mutex.new
    @server = Puma::Server.new(self, nil, min_threads: 0, max_threads: 8, log_writer: Puma::LogWriter.null)
    @address = "http://127.0.0.1:#{@server.add_tcp_listener('127.0.0.1', 0).addr[1]}"
    @server.run
  end

  def stop
    @server.stop(true)
  end

  # From now on it refuses the refresh tokens that it gave.
  def forget
    @refresh_tokens.clear
  end

  def to(path)
    calls.select { |call| call.path == path }
  end

  def call(env)
    call = Call.new(env['PATH_INFO'], env['QUERY_STRING'], env.slice('HTTP_AUTHORIZATION', 'HTTP_IDEMPOTENCY_KEY'),
                    env['rack.input'].read)
    @lock.synchronize { calls << call }

    call.path.start_with?('/v1/') ? api(env, call) : sign_in(env, call)
  end

  private

  def sign_in(env, call)
    case call.path
    when '/.well-known/oauth-authorization-server' then Gate.json(about)
    when '/oauth/register' then Gate.json({ client_id: 'tp-app' }, 201)
    when '/oauth/token' then token(env, URI.decode_www_form(call.body).to_h)
    else [200, {}, []]
    end
  end

  def about
    names = { authorization: 'authorize', token: 'token', registration: 'register', revocation: 'revoke' }

    { issuer: address, **names.to_h { |name, path| [:"#{name}_endpoint", "#{address}/oauth/#{path}"] } }
  end

  def token(env, sent)
    return no_answer(env) unless answers

    @lock.synchronize do
      if sent['grant_type'] == 'refresh_token' && !@refresh_tokens.delete(sent['refresh_token'])
        return Gate.json({ error: 'invalid_grant' }, 400)
      end

      @count += 1
      @refresh_tokens << "refresh-#{@count}"
      Gate.json({ access_token: "access-#{@count}", refresh_token: "refresh-#{@count}", expires_in: lasts,
                  scope: 'read:account' })
    end
  end

  def api(env, call)
    return no_answer(env) unless answers
    return Gate::Refused.new(401, 'unauthorized', 'Over.').answer if ended

    status, headers, body = Gate.json(call.path == '/v1/account' ? ACCOUNT : { path: call.path, query: call.query })
    return [status, headers, body] unless packed

    [status, headers.merge('content-encoding' => 'gzip'), [Zlib.gzip(body.join)]]
  end

  # Closes the connection.
  def no_answer(env)
    env['rack.hijack'].call.close
    [200, {}, []]
  end
end

class TestGate < Minitest::Test
  def setup
    @fake = FakeTradersPost.new
    @app = App.new(api: @fake.address, address: HERE, client_addresses: [CLIENT, 'http://localhost/'])
  end

  def teardown
    @fake.stop
  end

  def test_the_client_gets_a_token_of_this_server_and_never_one_of_traderspost
    back = come_back(code: 'tp-code')
    assert back['location'].start_with?("#{CLIENT}?")
    assert_equal ['mine', HERE], query(back).values_at('state', 'iss')
    answer = take(query(back)['code'])
    refute_match(/access-1|refresh/, answer.body)

    headers = { 'HTTP_AUTHORIZATION' => "Bearer #{read(answer)['access_token']}" }
    assert_equal ACCOUNT, read(get('/v1/account', headers))
    assert_equal({ 'hello' => 'Test account' }, read(get('/hello', headers)))
    assert_equal ['Bearer access-1'], tokens_sent
  end

  def test_a_sign_in_only_goes_back_to_the_client
    ['https://evil.test/', 'com.example.app://other', 'http://localhost.evil.test/', 'http://localhost/x', '',
     "http://localhost/\nhttps://evil.test/"].each do |address|
      assert_equal 400, ask(address: address).status, address
    end
    assert_equal 302, ask(address: 'http://localhost:8081').status
  end

  def test_it_never_asks_for_real_money
    asked = query(ask(scope: 'read:account write:trading:live write:trading:paper'))
    assert_equal 'read:account write:trading:paper', asked['scope']
  end

  def test_a_code_works_once_and_only_for_who_asked
    code = query(come_back(code: 'tp-code'))['code']
    assert_equal({ 'error' => 'invalid_grant' }, read(take(code, 'w' * 43)))
    code = query(come_back(code: 'tp-code'))['code']
    assert_equal 200, take(code).status
    assert_equal 400, take(code).status
  end

  def test_the_person_can_say_no
    assert_equal 'access_denied', query(come_back(error: 'access_denied'))['error']
    assert_equal 400, get('/oauth/back?state=invented&code=x').status
  end

  def test_a_sign_in_without_an_answer_goes_back_to_the_client
    asked = query(ask)
    @fake.answers = false
    back = get("/oauth/back?#{URI.encode_www_form(state: asked['state'], iss: @fake.address, code: 'tp-code')}")
    assert back['location'].start_with?("#{CLIENT}?")
    assert_equal({ 'state' => 'mine', 'iss' => HERE, 'error' => 'server_error' }, query(back))
  end

  def test_only_allowed_calls_are_passed_on
    assert_equal 401, get('/v1/account').status
    assert_equal 401, get('/hello', 'HTTP_AUTHORIZATION' => 'Bearer invented').status
    headers = sign_in
    path = '/v1/connection-accounts/abc/positions/BTC%2FUSD'
    passed = get("#{path}?cursor=a%2Fb&limit=5", headers)
    assert_equal({ 'path' => path, 'query' => 'cursor=a%2Fb&limit=5' }, read(passed))
    before = @fake.calls.length
    [%w[POST /v1/connection-accounts/abc/orders], %w[DELETE /v1/strategies/abc], %w[GET /v1/%2e%2e/oauth/token],
     %w[GET /v1//evil]].each do |method, address|
      assert_equal 403, send_to(method, address, headers).status, address
    end
    assert_equal before, @fake.calls.length
  end

  def test_a_call_is_sent_once_even_without_an_answer
    headers = sign_in
    @fake.answers = false
    with(:ALLOWED, [['GET', %r{/v1/orders}], ['POST', %r{/v1/orders}]]) do
      answer = send_to('POST', '/v1/orders', { **headers, 'HTTP_IDEMPOTENCY_KEY' => 'one' }, '{"symbol":"AAPL"}')
      assert_equal [504, 'no_answer'], [answer.status, read(answer)['code']]
      assert_equal 1, @fake.to('/v1/orders').length
      sent = @fake.to('/v1/orders').first
      assert_equal ['one', '{"symbol":"AAPL"}'], [sent.headers['HTTP_IDEMPOTENCY_KEY'], sent.body]
      # Net::HTTP would send this one again.
      assert_equal 504, get('/v1/orders', headers).status
      assert_equal 2, @fake.to('/v1/orders').length
    end
  end

  def test_a_packed_answer_is_unpacked
    headers = sign_in
    @fake.packed = true
    assert_equal ACCOUNT, read(get('/v1/account', headers))
  end

  def test_calls_that_come_together_share_one_renewal
    @fake.lasts = 30
    headers = sign_in
    @fake.lasts = 3600
    answers = Array.new(5) { Thread.new { get('/v1/account', headers).status } }.map(&:value)
    assert_equal [200] * 5, answers
    assert_equal 2, @fake.to('/oauth/token').length
    assert_equal ['Bearer access-2'], tokens_sent
  end

  def test_a_refresh_token_is_never_sent_twice
    @fake.lasts = 30
    headers = sign_in
    @fake.answers = false
    assert_equal 504, get('/v1/account', headers).status
    @fake.answers = true
    assert_equal 401, get('/v1/account', headers).status
    assert_equal 401, get('/hello', headers).status
    assert_equal 2, @fake.to('/oauth/token').length
  end

  def test_a_refused_renewal_ends_the_sign_in
    %w[/hello /v1/account].each do |path|
      @fake.lasts = 30
      headers = sign_in
      @fake.forget
      answer = get(path, headers)
      assert_equal [401, 'application/problem+json'], [answer.status, answer['content-type']], path
    end
  end

  def test_signing_out_ends_it_at_traderspost_too
    headers = sign_in
    post('/oauth/revoke', token: headers['HTTP_AUTHORIZATION'].delete_prefix('Bearer '))
    assert_includes @fake.to('/oauth/revoke').first.body, 'refresh-1'
    assert_equal 401, get('/v1/account', headers).status
  end

  def test_what_traderspost_refuses_is_refused_here_too
    headers = sign_in
    @fake.ended = true
    %w[/hello /v1/account].each do |path|
      answer = get(path, headers)
      assert_equal [401, 'application/problem+json'], [answer.status, answer['content-type']], path
    end
  end

  def test_it_registers_again_before_traderspost_forgets_it
    2.times { sign_in }
    assert_equal 1, @fake.to('/oauth/register').length
    with(:REGISTERED_SECONDS, -1) { 2.times { sign_in } }
    assert_equal 2, @fake.to('/oauth/register').length
  end

  private

  def send_to(method, address, headers = {}, body = '')
    Rack::MockRequest.new(@app).request(method, address, { input: body, **headers })
  end

  def get(address, headers = {})
    send_to('GET', address, headers)
  end

  def post(address, form)
    send_to('POST', address, {}, URI.encode_www_form(form))
  end

  def read(answer)
    JSON.parse(answer.body)
  end

  def query(answer)
    URI.decode_www_form(answer['location'].partition('?').last).to_h
  end

  def tokens_sent
    @fake.to('/v1/account').map { |call| call.headers['HTTP_AUTHORIZATION'] }.uniq
  end

  def ask(address: CLIENT, scope: 'read:account')
    asked = { redirect_uri: address, state: 'mine', scope: scope, code_challenge_method: 'S256',
              code_challenge: TradersPost::OAuth.code_challenge(VERIFIER) }
    get("/oauth/authorize?#{URI.encode_www_form(asked)}")
  end

  def come_back(**answer)
    get("/oauth/back?#{URI.encode_www_form(state: query(ask)['state'], iss: @fake.address, **answer)}")
  end

  def take(code, verifier = VERIFIER)
    post('/oauth/token', code: code, redirect_uri: CLIENT, code_verifier: verifier)
  end

  def sign_in
    { 'HTTP_AUTHORIZATION' => "Bearer #{read(take(query(come_back(code: 'tp-code'))['code']))['access_token']}" }
  end

  # Another value for a constant of the gate, for as long as the block takes.
  def with(name, value)
    before = Gate.const_get(name)
    change(name, value)
    yield
  ensure
    change(name, before)
  end

  def change(name, value)
    Gate.send(:remove_const, name)
    Gate.const_set(name, value)
  end
end
