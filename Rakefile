require 'minitest/test_task'
require 'rubocop/rake_task'

Minitest::TestTask.create
RuboCop::RakeTask.new(:lint)

task default: %i[lint test]
