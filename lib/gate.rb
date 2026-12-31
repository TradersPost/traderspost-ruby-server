require 'digest'
require 'json'
require 'net/http'
require 'openssl'
require 'rack'
require 'securerandom'
require 'traderspost'

# Stands between the client of this app and TradersPost.
#
# To the client it looks like TradersPost: the same sign-in and the same calls, so the client only needs this address in
# place of the real one. But the tokens of TradersPost stay here. The client gets a token of this server, which opens
# nothing else. It is sent in a header and never in a cookie, so no other page can use it and there is nothing to forge.
class Gate
  # What the client may call: it can read everything, and open the live stream. Anything else is refused, orders too.
  # Add what your app needs, one line each, such as ['POST', %r{/v1/connection-accounts/[^/]+/orders}]. A pattern has to
  # match the whole path.
  ALLOWED = [
    ['GET', %r{/v1(/[A-Za-z0-9%][A-Za-z0-9._~:=!%-]*)+}],
    ['POST', %r{/v1/streaming/sessions}]
  ].freeze
  # What the client may ask for. Trading with real money is not in it.
  SCOPES = [
    TradersPost::Scope::READ_ACCOUNT, TradersPost::Scope::READ_TRADING, TradersPost::Scope::WRITE_TRADING_PAPER,
    TradersPost::Scope::STREAM_MARKET, TradersPost::Scope::STREAM_TRADING
  ].freeze

  SENT_ON = %w[accept content-type idempotency-key].freeze
  SENT_BACK = %w[content-type retry-after x-request-id].freeze
  SIGN_IN_SECONDS = 600
  SESSION_SECONDS = 30 * 24 * 3600
  # TradersPost deletes an app that nobody signed in to for 30 days.
  REGISTERED_SECONDS = 29 * 24 * 3600
  TIMEOUT = 30
  NO_ANSWER = [
    TradersPost::Error, SystemCallError, SocketError, IOError, Timeout::Error, OpenSSL::SSL::SSLError,
    Net::ProtocolError, Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Zlib::Error
  ].freeze

  ROUTES = {
    '/.well-known/oauth-authorization-server' => ['GET', :about],
    '/oauth/register' => ['POST', :register],
    '/oauth/authorize' => ['GET', :authorize],
    '/oauth/back' => ['GET', :back],
    '/oauth/token' => ['POST', :token],
    '/oauth/revoke' => ['POST', :revoke]
  }.freeze

  # An answer that says no, as TradersPost writes it.
  class Refused < StandardError
    attr_reader :answer

    def initialize(status, code, detail)
      super(detail)
      problem = { type: 'about:blank', title: detail, status: status, code: code, detail: detail }
      @answer = Gate.json(problem, status, 'content-type' => 'application/problem+json')
    end
  end

  # This server, as an app that TradersPost knows. Tokens are only renewed by the app they were given to.
  Registered = Struct.new(:oauth, :issuer, :ends)

  # What is kept while the person is at TradersPost: what the client asked, and what this server asked for it.
  SignIn = Struct.new(:client_address, :client_state, :client_challenge, :traderspost, :state, :code_verifier, :ends,
                      :tokens)

  # Somebody who is signed in.
  Session = Struct.new(:oauth, :tokens, :ends, :lock)

  def self.json(body, status = 200, headers = {})
    [status, { 'content-type' => 'application/json' }.merge(headers), [JSON.generate(body)]]
  end

  # `address` is that of this server, and `client_addresses` are the only ones a sign-in goes back to: a scheme of the
  # app or a page.
  #
  # Everything is kept in memory: after a restart people sign in again. To keep it, use a store that encrypts it, and
  # one lock for all processes.
  def initialize(api:, address:, name:, client_addresses:)
    @api = api
    @address = address
    @name = name
    @client_addresses = client_addresses.map { |one| without_port(one) }
    @sign_ins = {}
    @sessions = {}
    @lock = Mutex.new # for the two above
    @registering = Mutex.new
  end

  def call(request)
    path = request.path_info
    return pass_on(request) if path.start_with?('/v1/')

    method, action = ROUTES[path]
    raise Refused.new(404, 'not_found', 'There is nothing here.') unless action
    raise Refused.new(405, 'method_not_allowed', "This needs a #{method}.") unless request.request_method == method

    send(action, request)
  end

  # --- For your own calls ---

  # The SDK for the person who sent the request. Raises a 401 when nobody is signed in, or when the sign-in has ended.
  def traderspost(request)
    session = session_of(request)
    access_token(session)

    TradersPost::Client.new(token_provider: -> { access_token(session) }, base_url: @api, timeout: TIMEOUT)
  end

  private

  # --- The sign-in, as the client sees it ---

  def about(_request)
    at = "#{@address}/oauth"

    Gate.json({
                issuer: @address,
                authorization_endpoint: "#{at}/authorize",
                token_endpoint: "#{at}/token",
                registration_endpoint: "#{at}/register",
                revocation_endpoint: "#{at}/revoke",
                response_types_supported: ['code'],
                grant_types_supported: ['authorization_code'],
                code_challenge_methods_supported: ['S256'],
                token_endpoint_auth_methods_supported: ['none'],
                authorization_response_iss_parameter_supported: true
              })
  end

  # There is one client, this app's own.
  def register(_request)
    Gate.json({ client_id: 'client', token_endpoint_auth_method: 'none' }, 201)
  end

  # Sends the person on to TradersPost. The client proves with its challenge that it is the one that asked.
  def authorize(request)
    asked = fields(request.query_string)
    address = asked['redirect_uri'].to_s
    unless @client_addresses.include?(without_port(address))
      raise Refused.new(400, 'invalid_request', 'This address is not one of the client of this app.')
    end
    if asked['code_challenge_method'] != 'S256' || asked['code_challenge'].to_s.empty?
      raise Refused.new(400, 'invalid_request', 'A sign-in needs a code challenge.')
    end

    traderspost = registered
    ours = traderspost.oauth.new_authorization_request(redirect_uri: back_address, scopes: scopes(asked['scope']))
    keep_sign_in(ours.state, SignIn.new(address, asked['state'].to_s, asked['code_challenge'], traderspost, ours.state,
                                        ours.code_verifier, now + SIGN_IN_SECONDS))

    redirect(ours.url)
  end

  # TradersPost sends the person here. The tokens stay, and the client gets a code of this server.
  def back(request)
    sign_in = take_sign_in(fields(request.query_string)['state'])
    raise Refused.new(400, 'invalid_request', 'This sign-in is over. Start it again.') unless sign_in

    answer = { state: sign_in.client_state, iss: @address }
    begin
      sign_in.tokens = exchange(sign_in, "#{back_address}?#{request.query_string}")
      answer[:code] = SecureRandom.urlsafe_base64(32)
      keep_sign_in(digest(answer[:code]), sign_in)
    rescue TradersPost::Error => e # it said no, or did not answer
      answer[:error] = e.code == 'access_denied' ? 'access_denied' : 'server_error'
    end
    mark = sign_in.client_address.include?('?') ? '&' : '?'

    redirect("#{sign_in.client_address}#{mark}#{URI.encode_www_form(answer)}")
  end

  # Takes the code, once, for a token of this server.
  def token(request)
    sent = fields(request.body&.read)
    sign_in = take_sign_in(digest(sent['code']))
    return Gate.json({ error: 'invalid_grant' }, 400) unless sign_in&.tokens && asked_by?(sign_in, sent)

    token = SecureRandom.urlsafe_base64(32)
    session = Session.new(sign_in.traderspost.oauth, sign_in.tokens, now + SESSION_SECONDS, Mutex.new)
    @lock.synchronize { @sessions[digest(token)] = session }
    scope = sign_in.tokens.scopes.join(' ')

    Gate.json({ access_token: token, token_type: 'Bearer', expires_in: SESSION_SECONDS, scope: scope },
              200, 'cache-control' => 'no-store')
  end

  # Signs out: here, and at TradersPost.
  def revoke(request)
    token = fields(request.body&.read)['token']
    session = @lock.synchronize { @sessions.delete(digest(token)) }
    session&.lock&.synchronize { session.oauth.revoke(session.tokens.refresh_token || session.tokens.access_token) }

    [200, {}, []]
  end

  def exchange(sign_in, address)
    traderspost = sign_in.traderspost
    code = TradersPost::OAuth.parse_callback(address, state: sign_in.state, issuer: traderspost.issuer)
    tokens = traderspost.oauth.exchange(code: code, redirect_uri: back_address, code_verifier: sign_in.code_verifier)
    traderspost.ends = now + REGISTERED_SECONDS

    tokens
  end

  def asked_by?(sign_in, sent)
    challenge = TradersPost::OAuth.code_challenge(sent['code_verifier'])

    sent['redirect_uri'] == sign_in.client_address &&
      Rack::Utils.secure_compare(challenge, sign_in.client_challenge)
  end

  # --- The calls ---

  # Sends an allowed call to TradersPost, once. It is never repeated: an order without an answer may have reached the
  # broker.
  def pass_on(request)
    session = session_of(request)
    unless allowed?(request.request_method, request.path_info)
      raise Refused.new(403, 'not_allowed_here', 'The server of this app does not pass on this call.')
    end

    answer = send_on(request, access_token(session))

    [answer.code.to_i, SENT_BACK.filter_map { |name| [name, answer[name]] if answer[name] }.to_h, [answer.body.to_s]]
  rescue *NO_ANSWER
    raise Refused.new(504, 'no_answer',
                      'TradersPost did not answer. The call may have arrived: look before you repeat it.')
  end

  def allowed?(method, path)
    !path.downcase.include?('%2e') &&
      ALLOWED.any? { |allowed, pattern| method == allowed && path.match?(/\A(?:#{pattern})\z/) }
  end

  # Net::HTTP follows no redirect. It asks for a packed answer by itself, and unpacks it.
  def send_on(request, token)
    api = URI(@api)
    http = Net::HTTP.new(api.host, api.port)
    http.use_ssl = api.scheme == 'https'
    http.open_timeout = http.read_timeout = http.write_timeout = TIMEOUT
    http.max_retries = 0 # without this it sends a GET again when there is no answer
    http.ignore_eof = false # an answer that was cut short is no answer

    http.request(call_to(api, request, token))
  end

  def call_to(api, request, token)
    address = "#{api.path}#{request.path_info}"
    address += "?#{request.query_string}" unless request.query_string.empty?
    has_body = request.request_method != 'GET'
    call = Net::HTTPGenericRequest.new(request.request_method, has_body, true, address)
    SENT_ON.each { |name| call[name] = header(request, name) if header(request, name) }
    call['authorization'] = "Bearer #{token}"
    if has_body
      call.body = request.body&.read.to_s
      call['content-type'] ||= 'application/json' # an older Ruby would call it a form
    end

    call
  end

  def header(request, name)
    key = name.upcase.tr('-', '_')

    request.get_header(key == 'CONTENT_TYPE' ? key : "HTTP_#{key}")
  end

  def session_of(request)
    scheme, _, token = request.get_header('HTTP_AUTHORIZATION').to_s.partition(' ')
    session = @lock.synchronize { @sessions[digest(token)] } if scheme.casecmp?('bearer')
    raise Refused.new(401, 'unauthorized', 'Sign in first.') if session.nil? || session.ends < now

    session
  end

  # The token for TradersPost, renewed when it is about to end. The renewal goes on when the caller gives up, as Puma
  # does not stop a thread for that.
  def access_token(session)
    session.lock.synchronize do
      renew(session) if session.tokens.expired?(60)

      session.tokens.access_token
    end
  end

  def renew(session)
    refresh_token = session.tokens.refresh_token
    raise Refused.new(401, 'unauthorized', 'The sign-in has ended. Sign in again.') unless refresh_token

    # Gone before it is sent: sending one twice ends the whole sign-in.
    session.tokens.refresh_token = nil
    begin
      session.tokens = session.oauth.refresh(refresh_token: refresh_token)
    rescue TradersPost::OAuthError => e
      raise Refused.new(401, 'unauthorized', 'The sign-in has ended. Sign in again.') unless e.retryable?

      session.tokens.refresh_token = refresh_token # it was refused before it was spent
      raise
    end
  end

  # Makes this server known to TradersPost, at the first sign-in.
  def registered
    @registering.synchronize do
      next @registered if @registered && @registered.ends >= now

      oauth = TradersPost::OAuth.new(base_url: @api, timeout: TIMEOUT)
      metadata = oauth.discover
      app = oauth.register(name: @name, redirect_uris: [back_address])
      oauth = TradersPost::OAuth.new(client_id: app.client_id, base_url: @api, timeout: TIMEOUT)
      @registered = Registered.new(oauth.with_metadata(metadata), metadata.issuer, now + REGISTERED_SECONDS)
    end
  end

  def keep_sign_in(key, sign_in)
    forget_old
    @lock.synchronize { @sign_ins[key] = sign_in }
  end

  def take_sign_in(key)
    forget_old
    @lock.synchronize { @sign_ins.delete(key) }
  end

  def forget_old
    @lock.synchronize { [@sign_ins, @sessions].each { |all| all.delete_if { |_, one| one.ends <= now } } }
  end

  def scopes(asked)
    wanted = SCOPES & asked.to_s.split

    wanted.empty? ? [TradersPost::Scope::READ_ACCOUNT] : wanted
  end

  def back_address
    "#{@address}/oauth/back"
  end

  # On this computer the port can change, so it does not count there.
  def without_port(address)
    here = address.match(%r{\A(http://(?:localhost|127\.0\.0\.1))(?::[0-9]+)?/?\z})

    here ? "#{here[1]}/" : address
  end

  def fields(form)
    URI.decode_www_form(form.to_s).reverse.to_h
  rescue ArgumentError
    raise Refused.new(400, 'invalid_request', 'This is not a form.')
  end

  def redirect(address)
    [302, { 'location' => address }, []]
  end

  def digest(secret)
    Digest::SHA256.hexdigest(secret.to_s)
  end

  def now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
