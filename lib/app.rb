require 'rack'
require_relative 'gate'

class App
  # Where a sign-in may go back to: the client of this app, in a browser on this computer and on a phone. The last is
  # the `scheme` in its app.json.
  CLIENT_ADDRESSES = %w[
    http://localhost/
    http://127.0.0.1/
    com.example.traderspostrubyserver://signed-in
  ].freeze

  # Any page may ask, as only the client has a token. There are no cookies.
  ANY_PAGE = { 'access-control-allow-origin' => '*', 'access-control-expose-headers' => '*' }.freeze

  def self.from_environment
    # With --demo it talks to the pretend TradersPost server that `npm run demo` of the client starts.
    api = ARGV.include?('--demo') ? 'http://127.0.0.1:8898' : 'https://api.traderspost.io'

    new(
      api: setting('TRADERSPOST_BASE_URL', api),
      address: setting('ADDRESS', "http://127.0.0.1:#{port}"),
      client_addresses: setting('CLIENT_ADDRESSES', CLIENT_ADDRESSES.join(' ')).split
    )
  end

  def self.host
    setting('HOST', '127.0.0.1')
  end

  def self.port
    Integer(setting('PORT', '8000'), 10)
  end

  def self.setting(name, default)
    value = ENV.fetch(name, '')

    value.empty? ? default : value
  end
  private_class_method :setting

  def initialize(api:, address:, client_addresses:)
    @gate = Gate.new(
      api: api,
      address: address,
      name: 'traderspost-ruby-server',
      client_addresses: client_addresses
    )
  end

  def call(env)
    request = Rack::Request.new(env)
    status, headers, body = request.options? ? may_ask(request) : answer(request)

    [status, headers.merge(ANY_PAGE), body]
  end

  private

  def answer(request)
    case [request.request_method, request.path_info]
    when ['GET', '/hello'] then hello(request)
    else @gate.call(request)
    end
  rescue Gate::Refused => e
    e.answer
  rescue TradersPost::Error => e
    failed(e)
  rescue StandardError => e
    # Only what and where: the message can have a token in it.
    warn "#{e.class} at #{e.backtrace&.first}"
    Gate::Refused.new(500, 'server_error', 'Something went wrong here.').answer
  end

  # A call of your own, made with the SDK for the person who is signed in. Your server starts here.
  def hello(request)
    account = @gate.traderspost(request).account.get

    Gate.json({ hello: account.name })
  end

  # TradersPost refused a call of your own, or did not answer.
  def failed(error)
    # The sign-in ended between two calls: the SDK wraps what the gate said.
    return error.cause.answer if error.cause.is_a?(Gate::Refused)

    status = error.is_a?(TradersPost::ApiError) && error.status.to_i >= 400 ? error.status : 502

    Gate::Refused.new(status, 'traderspost_failed', 'TradersPost did not do this.').answer
  end

  def may_ask(request)
    headers = {
      'access-control-allow-methods' => 'GET, POST, PUT, PATCH, DELETE',
      'access-control-allow-headers' => request.get_header('HTTP_ACCESS_CONTROL_REQUEST_HEADERS') || '*',
      'access-control-max-age' => '600'
    }

    [204, headers, []]
  end
end
