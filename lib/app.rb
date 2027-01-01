require 'traderspost/relay'
require_relative 'alerts'

# Your own code. Your server starts here.
class App
  # What the client may call: it can read everything, and open the live data. Anything else is refused, orders too. Add
  # what your app needs, one line each, such as ['POST', %r{/v1/connection-accounts/[^/]+/orders}].
  ALLOWED = [
    ['GET', %r{/v1(/[A-Za-z0-9%][A-Za-z0-9._~:=!%-]*)+}],
    ['POST', %r{/v1/streaming/sessions}]
  ].freeze

  # What the client may ask for. Trading with real money is not in it.
  SCOPES = [
    TradersPost::Scope::READ_ACCOUNT,
    TradersPost::Scope::READ_TRADING,
    TradersPost::Scope::WRITE_TRADING_PAPER,
    TradersPost::Scope::STREAM_MARKET,
    TradersPost::Scope::STREAM_TRADING
  ].freeze

  def initialize(alerts: Alerts.new)
    @alerts = alerts
  end

  # @param settings [Settings]
  # @param store [Postgres, nil] without one sign-ins are in memory, and gone when the server stops
  def server(settings, store = nil)
    server = TradersPost::Relay::Server.new(
      name: 'traderspost-ruby-server', allowed: ALLOWED, scopes: SCOPES, store: store,
      start: method(:start), happened: method(:happened), before: method(:before), **settings.relay
    )
    server.handle('GET /hello') { |request, who| hello(request, who) }

    server
  end

  private

  # Called when your code begins for a person: when their app opens live data, or with ALWAYS_ON as soon as they signed
  # in and after each restart. What it subscribes to goes on until they close the app, or with ALWAYS_ON for as long as
  # they are signed in.
  def start(who)
    who.subscribe(:trading)
    # Prices for a strategy of your own come the same way, from the data of TradersPost or of a broker account:
    #
    #     who.subscribe(:market, { channels: ['bars'], symbols: ['AAPL'], timeframe: '1m', sources: ['traderspost'] })
  end

  # Gets all of it, in order: orders, positions and prices. `who.client` is the SDK for the person. Code that waits uses
  # `stop.sleep` and ends when that says false: then it must not run for this person here any more.
  def happened(who, event, _stop)
    @alerts.happened(who, event)
  end

  # Called before the client changes something, such as an order. Change its `body`, or refuse it:
  #
  #     raise TradersPost::Relay::Refused.new(403, 'not_this_one', 'This app does not trade it.')
  def before(change); end

  # A call of your own.
  def hello(_request, who)
    TradersPost::Relay.json({ hello: who.name })
  end
end
