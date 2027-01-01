require 'traderspost'

# An example of your own code: it tells of every fill. With ALWAYS_ON it does so when no app is open too.
class Alerts
  # Where an alert goes. Here it is only printed. A mail, a text message or a chat goes in its place.
  PRINT = ->(_who, text) { puts text }

  # @param notify [#call] `(who, text)`
  def initialize(notify = PRINT)
    @notify = notify
    # Each person has a thread of their own.
    @lock = Mutex.new
    # How much of each order was filled when it was last heard of.
    @filled = {}
    # The accounts whose orders were heard of before.
    @known = {}
  end

  def happened(who, event)
    case event
    when TradersPost::Stream::OrderUpdate then changed(who, event)
    when TradersPost::Stream::Snapshot then compare(who, event) if event.channel == 'orders'
    end
  end

  private

  def changed(who, event)
    order = event.order
    return unless news?(who, event.context, order)

    fill = event.fill
    told = fill ? "Filled: #{order.side} #{fill['quantity']} #{order.symbol} at #{fill['price']}." : describe(order)
    @notify.call(who, told)
  end

  # The first snapshot says what was there before. A later one comes after an interruption, and tells what was missed.
  def compare(who, event)
    account = key_of(who, event.context)
    missed = @lock.synchronize do
      @known[account].tap { @known[account] ||= event.part == event.parts }
    end
    event.items.each do |order|
      @notify.call(who, describe(order)) if news?(who, event.context, order) && missed
    end
  end

  # Whether more of the order is filled than was known.
  def news?(who, context, order)
    return false unless order.id

    key = "#{key_of(who, context)} #{order.id}"
    before = @lock.synchronize { @filled[key].tap { @filled[key] = order.filled_quantity } }

    order.filled_quantity != before && order.filled_quantity.to_s.match?(/[1-9]/)
  end

  def key_of(who, context)
    "#{who.account_id} #{context.connection_account_id} #{context.mode}"
  end

  def describe(order)
    price = " at #{order.average_fill_price}" if order.average_fill_price

    "Filled: #{order.side} #{order.filled_quantity} #{order.symbol}#{price}."
  end
end
