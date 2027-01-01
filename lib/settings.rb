# What the environment says.
class Settings
  # Where a sign-in may go back to: the client of this app, in a browser on this computer and on a phone. The last is
  # the `scheme` in its app.json.
  CLIENT_ADDRESSES = 'http://localhost/ http://127.0.0.1/ com.example.traderspostrubyserver://signed-in'.freeze

  # @param demo [Boolean] with the pretend TradersPost server that `npm run demo` of the client starts
  def initialize(environment, demo: false)
    @environment = environment
    @demo = demo
  end

  def host
    setting('HOST', '127.0.0.1')
  end

  def port
    Integer(setting('PORT', '8000'), 10)
  end

  def address
    setting('ADDRESS', "http://127.0.0.1:#{port}")
  end

  # Without one sign-ins are in memory, and gone when the server stops.
  def database
    setting('DATABASE_URL', nil)
  end

  # What the relay has to know.
  def relay
    {
      api: setting('TRADERSPOST_BASE_URL', @demo ? 'http://127.0.0.1:8898' : 'https://api.traderspost.io'),
      address: address,
      client_addresses: setting('CLIENT_ADDRESSES', CLIENT_ADDRESSES).split,
      secret: setting('SECRET', nil),
      always_on: setting('ALWAYS_ON', nil) == 'true'
    }
  end

  private

  def setting(name, default)
    value = @environment.fetch(name, '')

    value.empty? ? default : value
  end
end
