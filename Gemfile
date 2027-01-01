source 'https://rubygems.org'

ruby '>= 3.2'

gem 'traderspost', '~> 0.7.0'
# It is not on RubyGems yet.
gem 'traderspost-relay', git: 'https://github.com/TradersPost/traderspost-ruby-relay', branch: 'main'

# Only for PostgreSQL, as `pg` needs libpq: bundle config set --local with postgres
group :postgres, optional: true do
  gem 'connection_pool', '~> 3.0'
  gem 'pg', '~> 1.6'
end

group :development do
  gem 'minitest', '~> 5.25'
  gem 'rake', '~> 13.0'
  gem 'rubocop', '~> 1.80', require: false
end
