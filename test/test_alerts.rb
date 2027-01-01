require 'minitest/autorun'
require 'json'
require_relative '../lib/alerts'

class AlertsTest < Minitest::Test
  Somebody = Struct.new(:account_id)

  def test_a_fill_is_told_once_also_when_it_was_missed
    @told = []
    @alerts = Alerts.new(->(_, text) { @told << text })

    snapshot(order('before', '5'), order('works', '0'))
    changed(order('works', '0'))
    changed(order('works', '3'), { quantity: '3', price: '199' })
    changed(order('works', '3')) # the same once more
    snapshot(order('before', '5'), order('works', '10'))
    snapshot(order('before', '5'), order('works', '10'))

    assert_equal ['Filled: buy 3 AAPL at 199.', 'Filled: buy 10 AAPL at 200.'], @told
  end

  private

  def order(id, filled)
    { id: id, symbol: 'AAPL', side: 'buy', filled_quantity: filled, average_fill_price: '200' }
  end

  def snapshot(*orders)
    hear('snapshot', { orders: orders })
  end

  def changed(order, fill = nil)
    hear('order', { order: order, fill: fill })
  end

  def hear(type, data)
    message = { type: type, channel: 'orders', context: { connection_account_id: 'a', mode: 'paper' },
                part: 1, parts: 1, data: data }
    @alerts.happened(Somebody.new('one'), TradersPost::Stream::Parser.parse(:trading, JSON.generate(message)))
  end
end
